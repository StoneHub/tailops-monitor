package dev.tailops.companion.protocol

import org.json.JSONObject
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.URI
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.security.SecureRandom
import java.time.Instant
import java.time.format.DateTimeFormatter
import java.util.Base64
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

data class CompanionPairingPayload(
    val version: Int = TailOpsCompanionCrypto.CURRENT_VERSION,
    val pairingID: String,
    val host: String,
    val port: Int,
    val name: String,
    val secret: String
) {
    companion object {
        fun parse(raw: String): CompanionPairingPayload? {
            val trimmed = raw.trim()
            val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
            if (!"tailops".equals(uri.scheme, ignoreCase = true)) return null
            if (!"pair".equals(uri.host, ignoreCase = true)) return null
            val rawQuery = uri.rawQuery ?: return null

            val params = LinkedHashMap<String, String>()
            for (pair in rawQuery.split('&')) {
                if (pair.isEmpty()) continue
                val idx = pair.indexOf('=')
                val rawKey = if (idx >= 0) pair.substring(0, idx) else pair
                val rawValue = if (idx >= 0) pair.substring(idx + 1) else ""
                val key = runCatching {
                    URLDecoder.decode(rawKey, StandardCharsets.UTF_8.name())
                }.getOrNull() ?: return null
                val value = runCatching {
                    URLDecoder.decode(rawValue, StandardCharsets.UTF_8.name())
                }.getOrNull() ?: return null
                params[key] = value
            }

            val version = params["v"]?.toIntOrNull() ?: return null
            if (version != TailOpsCompanionCrypto.CURRENT_VERSION) return null

            val pairingID = params["id"]?.trim() ?: return null
            if (runCatching { UUID.fromString(pairingID) }.isFailure) return null

            val host = params["host"]?.trim()?.removePrefix("[")?.removeSuffix("]") ?: return null
            if (host.isEmpty() || !TailnetAddressValidator.isTailnetHost(host)) return null

            val port = params["port"]?.toIntOrNull() ?: return null
            if (port !in 1..65535) return null

            val secret = params["secret"]?.trim() ?: return null
            val secretBytes = TailOpsCompanionCrypto.base64UrlDecode(secret) ?: return null
            if (secretBytes.size != TailOpsCompanionCrypto.KEY_BYTE_COUNT) return null

            val name = params["name"]?.trim().orEmpty().ifEmpty { host }
            return CompanionPairingPayload(
                version = version,
                pairingID = pairingID,
                host = host,
                port = port,
                name = name,
                secret = secret
            )
        }
    }
}

enum class CompanionEventKind(val wireValue: String) {
    OTP("otp"),
    PING("ping");

    companion object {
        fun fromWire(value: String): CompanionEventKind? =
            entries.firstOrNull { it.wireValue == value }
    }
}

data class CompanionEvent(
    val kind: CompanionEventKind,
    val messageID: String,
    val code: String? = null,
    val source: String? = null,
    val isTest: Boolean? = null,
    val sentAt: Instant,
    val expiresAt: Instant
)

data class CompanionEnvelope(
    val version: Int = TailOpsCompanionCrypto.CURRENT_VERSION,
    val pairingID: String,
    val nonce: String,
    val ciphertext: String
) {
    fun toJsonString(): String {
        val sb = StringBuilder(256)
        sb.append('{')
        sb.append("\"ciphertext\":").append(JSONObject.quote(ciphertext)).append(',')
        sb.append("\"nonce\":").append(JSONObject.quote(nonce)).append(',')
        sb.append("\"pairingID\":").append(JSONObject.quote(pairingID)).append(',')
        sb.append("\"version\":").append(version)
        sb.append('}')
        return sb.toString()
    }

    companion object {
        fun fromJsonString(json: String): CompanionEnvelope {
            val obj = JSONObject(json)
            return CompanionEnvelope(
                version = obj.getInt("version"),
                pairingID = obj.getString("pairingID"),
                nonce = obj.getString("nonce"),
                ciphertext = obj.getString("ciphertext")
            )
        }
    }
}

data class CompanionAcknowledgement(
    val accepted: Boolean,
    val messageID: String,
    val kind: String,
    val receivedAt: Instant
) {
    companion object {
        fun fromJsonString(json: String): CompanionAcknowledgement? = runCatching {
            val obj = JSONObject(json)
            CompanionAcknowledgement(
                accepted = obj.getBoolean("accepted"),
                messageID = obj.getString("messageID"),
                kind = obj.getString("kind"),
                receivedAt = Instant.parse(obj.getString("receivedAt"))
            )
        }.getOrNull()
    }
}

object TailOpsCompanionCrypto {
    const val CURRENT_VERSION = 1
    const val KEY_BYTE_COUNT = 32
    const val NONCE_BYTE_COUNT = 12
    const val TAG_BIT_LENGTH = 128
    const val TAG_BYTE_COUNT = 16

    private val secureRandom = SecureRandom()

    fun associatedData(version: Int, pairingID: String, nonce: String): ByteArray =
        "tailops-companion-v$version\u0000$pairingID\u0000$nonce".toByteArray(StandardCharsets.UTF_8)

    fun encodeEventJson(event: CompanionEvent): ByteArray {
        // Keys emitted in sorted ASCII order to match Swift JSONEncoder(.sortedKeys).
        val fields = ArrayList<String>(7)
        if (event.code != null) {
            fields.add("\"code\":${JSONObject.quote(event.code)}")
        }
        fields.add("\"expiresAt\":${JSONObject.quote(formatIso8601(event.expiresAt))}")
        if (event.isTest != null) {
            fields.add("\"isTest\":${event.isTest}")
        }
        fields.add("\"kind\":${JSONObject.quote(event.kind.wireValue)}")
        fields.add("\"messageID\":${JSONObject.quote(event.messageID)}")
        fields.add("\"sentAt\":${JSONObject.quote(formatIso8601(event.sentAt))}")
        if (event.source != null) {
            fields.add("\"source\":${JSONObject.quote(event.source)}")
        }
        return fields.joinToString(prefix = "{", separator = ",", postfix = "}")
            .toByteArray(StandardCharsets.UTF_8)
    }

    fun decodeEventJson(bytes: ByteArray): CompanionEvent {
        val obj = JSONObject(String(bytes, StandardCharsets.UTF_8))
        val kind = CompanionEventKind.fromWire(obj.getString("kind"))
            ?: throw IllegalArgumentException("Unsupported companion event kind")
        return CompanionEvent(
            kind = kind,
            messageID = obj.getString("messageID"),
            code = if (obj.has("code") && !obj.isNull("code")) obj.getString("code") else null,
            source = if (obj.has("source") && !obj.isNull("source")) obj.getString("source") else null,
            isTest = if (obj.has("isTest") && !obj.isNull("isTest")) obj.getBoolean("isTest") else null,
            sentAt = Instant.parse(obj.getString("sentAt")),
            expiresAt = Instant.parse(obj.getString("expiresAt"))
        )
    }

    fun seal(
        event: CompanionEvent,
        pairingID: String,
        secret: String,
        nonceBytes: ByteArray? = null
    ): CompanionEnvelope {
        val keyBytes = base64UrlDecode(secret)
            ?: throw IllegalArgumentException("Invalid pairing secret")
        require(keyBytes.size == KEY_BYTE_COUNT) { "Pairing secret must be 32 bytes" }

        val nonce = if (nonceBytes != null) {
            require(nonceBytes.size == NONCE_BYTE_COUNT) { "Nonce must be 12 bytes" }
            nonceBytes.copyOf()
        } else {
            ByteArray(NONCE_BYTE_COUNT).also(secureRandom::nextBytes)
        }

        val nonceString = base64UrlEncode(nonce)
        val aad = associatedData(CURRENT_VERSION, pairingID, nonceString)
        val plaintext = encodeEventJson(event)

        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(
            Cipher.ENCRYPT_MODE,
            SecretKeySpec(keyBytes, "AES"),
            GCMParameterSpec(TAG_BIT_LENGTH, nonce)
        )
        cipher.updateAAD(aad)
        val combined = cipher.doFinal(plaintext)

        return CompanionEnvelope(
            version = CURRENT_VERSION,
            pairingID = pairingID,
            nonce = nonceString,
            ciphertext = base64UrlEncode(combined)
        )
    }

    fun open(envelope: CompanionEnvelope, secret: String): CompanionEvent {
        require(envelope.version == CURRENT_VERSION) { "Unsupported envelope version" }
        val keyBytes = base64UrlDecode(secret)
            ?: throw IllegalArgumentException("Invalid pairing secret")
        require(keyBytes.size == KEY_BYTE_COUNT) { "Pairing secret must be 32 bytes" }

        val nonce = base64UrlDecode(envelope.nonce)
            ?: throw IllegalArgumentException("Invalid nonce")
        require(nonce.size == NONCE_BYTE_COUNT) { "Nonce must be 12 bytes" }

        val combined = base64UrlDecode(envelope.ciphertext)
            ?: throw IllegalArgumentException("Invalid ciphertext")
        require(combined.size > TAG_BYTE_COUNT) { "Ciphertext too short" }

        val aad = associatedData(envelope.version, envelope.pairingID, envelope.nonce)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(
            Cipher.DECRYPT_MODE,
            SecretKeySpec(keyBytes, "AES"),
            GCMParameterSpec(TAG_BIT_LENGTH, nonce)
        )
        cipher.updateAAD(aad)
        val plaintext = cipher.doFinal(combined)
        return decodeEventJson(plaintext)
    }

    fun base64UrlEncode(bytes: ByteArray): String =
        Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)

    fun base64UrlDecode(text: String): ByteArray? {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return null
        if (trimmed.contains('+') || trimmed.contains('/') || trimmed.contains('=')) return null
        if (trimmed.length % 4 == 1) return null
        return runCatching { Base64.getUrlDecoder().decode(trimmed) }.getOrNull()
    }

    private fun formatIso8601(instant: Instant): String =
        DateTimeFormatter.ISO_INSTANT.format(instant.truncatedTo(java.time.temporal.ChronoUnit.SECONDS))
}

object TailnetAddressValidator {
    private val magicDnsRegex = Regex("^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*\\.ts\\.net\\.?$")
    private val ipv4LiteralRegex = Regex("^(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})\\.(\\d{1,3})$")

    fun isTailnetHost(rawHost: String): Boolean {
        val host = rawHost.trim().removePrefix("[").removeSuffix("]").substringBefore('%')
        if (host.isEmpty()) return false

        val ipv4Match = ipv4LiteralRegex.matchEntire(host)
        if (ipv4Match != null) {
            val octets = ipv4Match.groupValues.drop(1).map { it.toIntOrNull() ?: return false }
            if (octets.any { it !in 0..255 }) return false
            // Tailscale CGNAT range: 100.64.0.0/10 (100.64.0.0 - 100.127.255.255)
            return octets[0] == 100 && (octets[1] and 0xC0) == 64
        }

        if (host.contains(':')) {
            val addr = runCatching { InetAddress.getByName(host) }.getOrNull() ?: return false
            if (addr !is Inet6Address) return false
            val bytes = addr.address
            if (bytes.size != 16) return false
            // Tailscale ULA prefix: fd7a:115c:a1e0::/48
            return (bytes[0].toInt() and 0xFF) == 0xFD &&
                (bytes[1].toInt() and 0xFF) == 0x7A &&
                (bytes[2].toInt() and 0xFF) == 0x11 &&
                (bytes[3].toInt() and 0xFF) == 0x5C &&
                (bytes[4].toInt() and 0xFF) == 0xA1 &&
                (bytes[5].toInt() and 0xFF) == 0xE0
        }

        return magicDnsRegex.matches(host)
    }

    fun isTailscaleUlaInetAddress(addr: InetAddress): Boolean {
        if (addr !is Inet6Address) return false
        val b = addr.address
        return b.size == 16 &&
            (b[0].toInt() and 0xFF) == 0xFD &&
            (b[1].toInt() and 0xFF) == 0x7A &&
            (b[2].toInt() and 0xFF) == 0x11 &&
            (b[3].toInt() and 0xFF) == 0x5C &&
            (b[4].toInt() and 0xFF) == 0xA1 &&
            (b[5].toInt() and 0xFF) == 0xE0
    }

    fun isTailscaleMagicDnsServer(addr: InetAddress): Boolean {
        return when (addr) {
            is Inet4Address -> {
                val b = addr.address
                (b[0].toInt() and 0xFF) == 100 &&
                    (b[1].toInt() and 0xFF) == 100 &&
                    (b[2].toInt() and 0xFF) == 100 &&
                    (b[3].toInt() and 0xFF) == 100
            }
            is Inet6Address -> {
                val b = addr.address
                isTailscaleUlaInetAddress(addr) &&
                    (6..14).all { b[it].toInt() == 0 } &&
                    (b[15].toInt() and 0xFF) == 0x53
            }
            else -> false
        }
    }

    /**
     * Distinguishes a Tailscale VPN interface from unrelated VPNs that may also use RFC 6598 CGNAT.
     */
    fun isTailscaleVpnLink(
        linkAddresses: List<InetAddress>,
        dnsServers: List<InetAddress>,
        domains: String?
    ): Boolean {
        if (linkAddresses.none { isTailnetInetAddress(it) }) return false
        if (linkAddresses.any { isTailscaleUlaInetAddress(it) }) return true
        if (dnsServers.any { isTailscaleMagicDnsServer(it) }) return true
        val domainTokens = domains?.split(',', ' ', ';')?.map { it.trim().lowercase() }.orEmpty()
        return domainTokens.any { it.endsWith(".ts.net") || it.endsWith(".ts.net.") }
    }

    fun isTailnetInetAddress(addr: InetAddress): Boolean {
        return when (addr) {
            is Inet4Address -> {
                val b = addr.address
                (b[0].toInt() and 0xFF) == 100 && ((b[1].toInt() and 0xFF) and 0xC0) == 64
            }
            is Inet6Address -> isTailscaleUlaInetAddress(addr)
            else -> false
        }
    }

    fun formatUrlHost(rawHost: String): String {
        val clean = rawHost.trim().removePrefix("[").removeSuffix("]").substringBefore('%')
        return if (clean.contains(':')) "[$clean]" else clean
    }
}
