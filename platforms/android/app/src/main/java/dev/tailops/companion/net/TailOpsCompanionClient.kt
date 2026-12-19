package dev.tailops.companion.net

import dev.tailops.companion.protocol.CompanionAcknowledgement
import dev.tailops.companion.protocol.CompanionEvent
import dev.tailops.companion.protocol.CompanionEventKind
import dev.tailops.companion.protocol.TailOpsCompanionCrypto
import dev.tailops.companion.protocol.TailnetAddressValidator
import dev.tailops.companion.storage.PairedMac
import java.io.IOException
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.URL
import java.nio.charset.StandardCharsets
import java.time.Instant
import java.util.UUID

sealed class CompanionSendResult {
    data class Delivered(val ack: CompanionAcknowledgement) : CompanionSendResult()
    data class Failed(val reason: String, val httpStatus: Int? = null) : CompanionSendResult()
}

object TailOpsCompanionClient {
    private const val CONNECT_TIMEOUT_MS = 5_000
    private const val READ_TIMEOUT_MS = 5_000
    private const val DEFAULT_TTL_SECONDS = 90L

    fun sendOtp(
        pairedMac: PairedMac,
        code: String,
        source: String,
        isTest: Boolean = false
    ): CompanionSendResult {
        val now = Instant.now()
        val event = CompanionEvent(
            kind = CompanionEventKind.OTP,
            messageID = UUID.randomUUID().toString().lowercase(),
            code = code,
            source = source,
            isTest = isTest,
            sentAt = now,
            expiresAt = now.plusSeconds(DEFAULT_TTL_SECONDS)
        )
        return sendEvent(pairedMac, event)
    }

    fun sendPing(pairedMac: PairedMac): CompanionSendResult {
        val now = Instant.now()
        val event = CompanionEvent(
            kind = CompanionEventKind.PING,
            messageID = UUID.randomUUID().toString().lowercase(),
            source = "TailOps Android",
            isTest = true,
            sentAt = now,
            expiresAt = now.plusSeconds(DEFAULT_TTL_SECONDS)
        )
        return sendEvent(pairedMac, event)
    }

    fun sendEvent(pairedMac: PairedMac, event: CompanionEvent): CompanionSendResult {
        if (!TailnetAddressValidator.isTailnetHost(pairedMac.host)) {
            return CompanionSendResult.Failed("Refused non-Tailscale destination host.")
        }

        val resolved = runCatching { InetAddress.getAllByName(pairedMac.host) }.getOrNull()
        if (resolved.isNullOrEmpty() || resolved.any { !TailnetAddressValidator.isTailnetInetAddress(it) }) {
            return CompanionSendResult.Failed("Mac host did not resolve to a Tailscale address.")
        }

        val envelope = runCatching {
            TailOpsCompanionCrypto.seal(
                event = event,
                pairingID = pairedMac.pairingID,
                secret = pairedMac.secret
            )
        }.getOrElse {
            return CompanionSendResult.Failed("Could not encrypt payload: ${it.message ?: "key error"}")
        }

        val bodyBytes = envelope.toJsonString().toByteArray(StandardCharsets.UTF_8)
        val urlHost = TailnetAddressValidator.formatUrlHost(pairedMac.host)
        val url = URL("http://$urlHost:${pairedMac.port}/companion/v1/event")

        var connection: HttpURLConnection? = null
        return try {
            connection = (url.openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = CONNECT_TIMEOUT_MS
                readTimeout = READ_TIMEOUT_MS
                doOutput = true
                useCaches = false
                setFixedLengthStreamingMode(bodyBytes.size)
                setRequestProperty("Content-Type", "application/json")
                setRequestProperty("Connection", "close")
            }

            connection.outputStream.use { out ->
                out.write(bodyBytes)
                out.flush()
            }

            val status = connection.responseCode
            val responseText = runCatching {
                val stream = if (status in 200..299) connection.inputStream else connection.errorStream
                stream?.bufferedReader(StandardCharsets.UTF_8)?.use { it.readText() }.orEmpty()
            }.getOrDefault("")

            when (status) {
                200 -> {
                    val ack = CompanionAcknowledgement.fromJsonString(responseText)
                    if (ack != null && ack.accepted && ack.messageID == event.messageID) {
                        CompanionSendResult.Delivered(ack)
                    } else {
                        CompanionSendResult.Failed("Invalid acknowledgement from Mac.", status)
                    }
                }
                401 -> CompanionSendResult.Failed("Mac rejected pairing key (re-pair needed).", status)
                409 -> CompanionSendResult.Failed("Duplicate event rejected by Mac.", status)
                503 -> CompanionSendResult.Failed("Mac companion receiver is turned off.", status)
                else -> CompanionSendResult.Failed("Mac returned HTTP $status.", status)
            }
        } catch (e: IOException) {
            CompanionSendResult.Failed("Mac unreachable over Tailscale (${e.javaClass.simpleName}).")
        } finally {
            connection?.disconnect()
        }
    }
}
