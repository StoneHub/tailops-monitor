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
            "auth(?:entication)?\\s+code|confirmation\\s+code|confirm(?:ation)?\\s+code|" +
            "access\\s+code|temporary\\s+(?:code|pin|password)|" +
            "verify\\s+(?:your|this|identity|account|login|phone|email|number)|" +
            "to\\s+verify|to\\s+confirm|to\\s+sign\\s+in|to\\s+log\\s+in|" +
            "security\\s+pin|verification\\s+pin|single[-\\s]?use\\s+code|" +
            "do\\s+not\\s+share\\s+(?:this|your)\\s+code|never\\s+share\\s+(?:this|your)\\s+code|" +
            "google\\s+verification|apple\\s+account\\s+code|apple\\s+id\\s+code" +
            ")\\b|(?:\\bG-\\d{4,8}\\b)",
        RegexOption.IGNORE_CASE
    )

    // Broader fallback context when the message explicitly says "code is 123456" / "code: 123456" / "123456 is your code".
    private val directCodePhraseRegex = Regex(
        "(?:\\b(?:code|pin|otp|passcode)\\s*(?:is|:|=|#|-)?\\s*(?:G-)?\\d{3}[-\\s]?\\d{3}\\b|" +
            "\\b(?:code|pin|otp|passcode)\\s*(?:is|:|=|#|-)?\\s*[A-Z0-9]{4,10}\\b|" +
            "\\b(?:G-)?\\d{4,8}\\s+is\\s+your\\s+(?:[a-z]+\\s+){0,3}(?:code|pin|otp|passcode)\\b)",
        RegexOption.IGNORE_CASE
    )

    // High-confidence pattern matches in priority order.
    private val googlePrefixedRegex = Regex("\\bG-(\\d{4,8})\\b")
    private val keywordBeforeCodeRegex = Regex(
        "(?:verification\\s+code|security\\s+code|login\\s+code|sign[-\\s]?in\\s+code|" +
            "one[-\\s]?time\\s+(?:code|passcode|password|pin)|passcode|otp|pin|code)" +
            "\\s*(?:is|:|=|#|-)?\\s*(?:G-)?(\\d{3}[-\\s]\\d{3}|\\d{4,8}|(?=[A-Za-z0-9]*\\d)(?=[A-Za-z0-9]*[A-Za-z])[A-Za-z0-9]{5,10})\\b",
        RegexOption.IGNORE_CASE
    )
    private val codeBeforeKeywordRegex = Regex(
        "\\b(?:G-)?(\\d{3}[-\\s]\\d{3}|\\d{4,8})\\s+(?:is\\s+your|is\\s+the)\\s+(?:[A-Za-z0-9-]+\\s+){0,3}(?:code|passcode|otp|pin)\\b",
        RegexOption.IGNORE_CASE
    )
    private val splitSixDigitRegex = Regex("\\b(\\d{3})[-\\s](\\d{3})\\b")
    private val standaloneNumericRegex = Regex("(?<![\\$\\+\\.\\d-])(\\d{4,8})(?!(?:\\.\\d|[\\d-]))")
    private val standaloneAlphanumericRegex = Regex("\\b(?=[A-Z0-9]*\\d)(?=[A-Z0-9]*[A-Z])([A-Z0-9]{6,10})\\b")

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
        val source = sanitizeSource(cleanTitle.ifEmpty { fallbackSource })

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

        val combined = if (cleanTitle.isNotEmpty() && cleanBody.isNotEmpty()) {
            "$cleanTitle\n$cleanBody"
        } else {
            cleanBody.ifEmpty { cleanTitle }
        }

        val hasAuthContext = authContextRegex.containsMatchIn(combined) ||
            directCodePhraseRegex.containsMatchIn(combined)
        if (!hasAuthContext) {
            return OtpExtractionResult.Ignored
        }

        // Strip URLs, phone numbers, currency amounts, and "card ending in 1234" before matching candidates.
        val scrubbed = combined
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

        val normalized = candidate?.replace("-", "")?.replace(" ", "")?.trim() ?: return OtpExtractionResult.Ignored
        if (!isValidCode(normalized)) return OtpExtractionResult.Ignored
        if (dateYearRegex.matches(normalized) && !keywordBeforeCodeRegex.containsMatchIn(scrubbed)) {
            return OtpExtractionResult.Ignored
        }

        return OtpExtractionResult.Extracted(code = normalized, source = source)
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
    private val recentHashes = LinkedHashMap<String, Long>()

    @Synchronized
    fun shouldProcess(code: String, source: String): Boolean {
        val now = clock()
        prune(now)
        val digest = hash("$source\u0000$code")
        val previous = recentHashes[digest]
        if (previous != null && now - previous < windowMillis) {
            return false
        }
        recentHashes[digest] = now
        if (recentHashes.size > 64) {
            val oldestKey = recentHashes.keys.firstOrNull()
            if (oldestKey != null) recentHashes.remove(oldestKey)
        }
        return true
    }

    private fun prune(now: Long) {
        val iterator = recentHashes.entries.iterator()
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
