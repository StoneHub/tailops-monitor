package dev.tailops.companion.otp

import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.Locale

sealed class OtpExtractionResult {
    data class Extracted(val code: String, val source: String) : OtpExtractionResult()
    data class Redacted(val source: String) : OtpExtractionResult()
    data object Ignored : OtpExtractionResult()
}

object OtpExtractor {
    private const val MIN_CODE_LENGTH = 4
    private const val MAX_CODE_LENGTH = 12

    private val outgoingPrefixRegex = Regex("^\\s*(you|me|draft)\\s*:", RegexOption.IGNORE_CASE)

    private val redactionPhrases = listOf(
        "sensitive notification content hidden",
        "sensitive content hidden",
        "content hidden",
        "contents hidden"
    )

    // Explicit authentication/verification phrasing required to avoid copying random numbers.
    private val authContextRegex = Regex(
        "\\b(" +
            "verification\\s+code|security\\s+code|login\\s+code|sign[-\\s]?in\\s+code|" +
            "passcode|one[-\\s]?time\\s+(?:code|passcode|password|pin)|" +
            "otp|2fa|mfa|two[-\\s]?factor|multi[-\\s]?factor|" +
            "auth(?:entication)?\\s+code|confirmation\\s+code|" +
            "access\\s+code|temporary\\s+(?:code|pin|password)|" +
            "verify\\s+(?:your|this|identity|account|login|phone|email|number)|" +
            "to\\s+verify|to\\s+confirm|to\\s+sign\\s+in|to\\s+log\\s+in|" +
            "security\\s+pin|verification\\s+pin|single[-\\s]?use\\s+code|" +
            "do\\s+not\\s+share\\s+(?:this|your)\\s+code|never\\s+share\\s+(?:this|your)\\s+code|" +
            "google\\s+verification|apple\\s+account\\s+code|apple\\s+id\\s+code" +
            ")\\b|(?:\\bG-\\d{4,8}\\b)",
        RegexOption.IGNORE_CASE
    )

    private val nonAuthContextRegex = Regex(
        "\\b(?:zip|postal|area|discount|promo|coupon|referral|gift|order|tracking|dress|error|status|color|bar|qr|source)\\s+code\\b",
        RegexOption.IGNORE_CASE
    )

    // High-confidence pattern matches in priority order.
    private val googlePrefixedRegex = Regex("\\bG-(\\d{4,8})\\b")
    private val keywordBeforeCodeRegex = Regex(
        "(?:verification\\s+code|security\\s+code|login\\s+code|sign[-\\s]?in\\s+code|" +
            "one[-\\s]?time\\s+(?:code|passcode|password|pin)|passcode|otp|pin|code)" +
            "\\s*(?:is|:|=|#|-)?\\s*(?:G-)?(\\d{3}[-\\s]\\d{3}|\\d{4,8}|(?=[A-Za-z0-9]*\\d)(?=[A-Za-z0-9]*[A-Za-z])[A-Za-z0-9]{5,10})(?![A-Za-z0-9])",
        RegexOption.IGNORE_CASE
    )
    private val codeBeforeKeywordRegex = Regex(
        "(?<![A-Za-z0-9])(?:G-)?(\\d{3}[-\\s]\\d{3}|\\d{4,8})\\s+(?:is\\s+your|is\\s+the)\\s+(?:[A-Za-z0-9-]+\\s+){0,3}(?:verification|security|login|sign[-\\s]?in|one[-\\s]?time|passcode|otp|auth(?:entication)?|confirmation)\\s*(?:code|passcode|otp|pin)?\\b",
        RegexOption.IGNORE_CASE
    )
    private val splitSixDigitRegex = Regex("(?<![A-Za-z0-9])(\\d{3})[-\\s](\\d{3})(?![A-Za-z0-9])")
    private val standaloneNumericRegex = Regex("(?<![A-Za-z0-9\\$\\+\\.\\-])(\\d{4,8})(?!(?:\\.\\d|[A-Za-z0-9\\-]))")
    private val standaloneAlphanumericRegex = Regex("(?<![A-Za-z0-9])(?=[A-Za-z0-9]*\\d)(?=[A-Za-z0-9]*[A-Za-z])([A-Za-z0-9]{6,10})(?![A-Za-z0-9])")

    private val urlRegex = Regex("https?://\\S+", RegexOption.IGNORE_CASE)
    private val phoneRegex = Regex("(?:\\+?\\d{1,2}[-\\s.]?)?(?:\\(\\d{3}\\)|\\d{3})[-\\s.]\\d{3}[-\\s.]\\d{4}\\b")
    private val cardEndingRegex = Regex("\\b(?:card|account|acct|ending\\s+in|ends\\s+in|last\\s+4)\\s*(?:#|xx+|\\*\\*+)?\\s*\\d{4}\\b", RegexOption.IGNORE_CASE)
    private val moneyRegex = Regex("[$€£¥]\\s*\\d[\\d,]*(?:\\.\\d{2})?")
    private val dateYearRegex = Regex("^(19|20)\\d{2}$")

    fun extract(
        title: String?,
        body: String?,
        fallbackSource: String = "Android"
    ): OtpExtractionResult {
        val cleanTitle = title?.trim().orEmpty()
        val cleanBody = body?.trim().orEmpty()
        // Always use originating app label so notification content (which may contain an OTP) never leaks as metadata.
        val source = sanitizeSource(fallbackSource)

        if (cleanBody.isEmpty() && cleanTitle.isEmpty()) {
            return OtpExtractionResult.Ignored
        }

        val combinedLower = "$cleanTitle\n$cleanBody".lowercase(Locale.US)
        if (redactionPhrases.any { combinedLower.contains(it) }) {
            return OtpExtractionResult.Redacted(source)
        }

        if (outgoingPrefixRegex.containsMatchIn(cleanBody)) {
            return OtpExtractionResult.Ignored
        }

        // Extract from body first so numeric sender shortcodes in the notification title never shadow the real OTP.
        if (cleanBody.isNotEmpty()) {
            val bodyHasAuth = hasAuthContext(cleanBody) || hasAuthContext(cleanTitle)
            if (bodyHasAuth) {
                extractCodeFromText(cleanBody)?.let { code ->
                    return OtpExtractionResult.Extracted(code = code, source = source)
                }
            }
        }

        // Fall back to title only when the title itself carries explicit authentication context.
        if (cleanTitle.isNotEmpty() && hasAuthContext(cleanTitle)) {
            extractCodeFromText(cleanTitle)?.let { code ->
                return OtpExtractionResult.Extracted(code = code, source = source)
            }
        }

        return OtpExtractionResult.Ignored
    }

    private fun hasAuthContext(text: String): Boolean {
        if (text.isEmpty()) return false
        if (nonAuthContextRegex.containsMatchIn(text) && !authContextRegex.containsMatchIn(text)) {
            return false
        }
        return authContextRegex.containsMatchIn(text)
    }

    private fun extractCodeFromText(text: String): String? {
        // Strip URLs, phone numbers, currency amounts, and "card ending in 1234" before matching candidates.
        val scrubbed = text
            .let { urlRegex.replace(it, " ") }
            .let { phoneRegex.replace(it, " ") }
            .let { moneyRegex.replace(it, " ") }
            .let { cardEndingRegex.replace(it, " ") }

        val candidate =
            googlePrefixedRegex.find(scrubbed)?.groupValues?.getOrNull(1)
                ?: keywordBeforeCodeRegex.find(scrubbed)?.groupValues?.getOrNull(1)
                ?: codeBeforeKeywordRegex.find(scrubbed)?.groupValues?.getOrNull(1)
                ?: splitSixDigitRegex.find(scrubbed)?.let { it.groupValues[1] + it.groupValues[2] }
                ?: pickBestStandaloneNumeric(scrubbed)
                ?: standaloneAlphanumericRegex.find(scrubbed)?.groupValues?.getOrNull(1)

        val normalized = candidate?.replace("-", "")?.replace(" ", "")?.trim() ?: return null
        if (!isValidCode(normalized)) return null
        if (dateYearRegex.matches(normalized) && !keywordBeforeCodeRegex.containsMatchIn(scrubbed)) {
            return null
        }
        return normalized
    }

    private fun pickBestStandaloneNumeric(text: String): String? {
        val matches = standaloneNumericRegex.findAll(text)
            .map { it.groupValues[1] }
            .filter { !dateYearRegex.matches(it) }
            .toList()
        // Prefer 6-digit codes, then 5/7/8-digit, then 4-digit.
        return matches.firstOrNull { it.length == 6 }
            ?: matches.firstOrNull { it.length in 5..8 }
            ?: matches.firstOrNull { it.length == 4 }
    }

    fun isValidCode(code: String): Boolean {
        if (code.length !in MIN_CODE_LENGTH..MAX_CODE_LENGTH) return false
        var hasDigit = false
        for (ch in code) {
            val isDigit = ch in '0'..'9'
            val isLetter = ch in 'A'..'Z' || ch in 'a'..'z'
            if (!isDigit && !isLetter) return false
            if (isDigit) hasDigit = true
        }
        return hasDigit
    }

    fun sanitizeSource(raw: String): String {
        val cleaned = buildString {
            for (ch in raw.trim()) {
                if (ch.code < 0x20 || ch.code == 0x7F) continue
                if (length >= 64) break
                append(ch)
            }
        }.trim()
        return cleaned.ifEmpty { "Android" }
    }
}

class OtpDeduplicator(
    private val windowMillis: Long = 90_000L,
    private val clock: () -> Long = { System.currentTimeMillis() }
) {
    private val inFlight = LinkedHashSet<String>()
    private val delivered = LinkedHashMap<String, Long>()

    @Synchronized
    fun tryBegin(pairingID: String, code: String, source: String): Boolean {
        val now = clock()
        prune(now)
        val digest = key(pairingID, code, source)
        if (inFlight.contains(digest)) return false
        val previous = delivered[digest]
        if (previous != null && now - previous < windowMillis) {
            return false
        }
        inFlight.add(digest)
        return true
    }

    @Synchronized
    fun markDelivered(pairingID: String, code: String, source: String) {
        val now = clock()
        prune(now)
        val digest = key(pairingID, code, source)
        inFlight.remove(digest)
        delivered[digest] = now
        if (delivered.size > 64) {
            val oldestKey = delivered.keys.firstOrNull()
            if (oldestKey != null) delivered.remove(oldestKey)
        }
    }

    @Synchronized
    fun markFailed(pairingID: String, code: String, source: String) {
        inFlight.remove(key(pairingID, code, source))
    }

    private fun key(pairingID: String, code: String, source: String): String =
        hash("$pairingID\u0000$source\u0000$code")

    private fun prune(now: Long) {
        val iterator = delivered.entries.iterator()
        while (iterator.hasNext()) {
            if (now - iterator.next().value >= windowMillis) {
                iterator.remove()
            }
        }
    }

    private fun hash(value: String): String {
        val bytes = MessageDigest.getInstance("SHA-256")
            .digest(value.toByteArray(StandardCharsets.UTF_8))
        return bytes.joinToString("") { "%02x".format(it) }
    }
}
