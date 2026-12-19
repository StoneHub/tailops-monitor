package dev.tailops.companion

import dev.tailops.companion.otp.OtpDeduplicator
import dev.tailops.companion.otp.OtpExtractionResult
import dev.tailops.companion.otp.OtpExtractor
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class OtpExtractorTest {
    @Test
    fun extractsCommonSmsAndRcsOtpFormatsUsingAppLabelAsSource() {
        assertEquals(
            OtpExtractionResult.Extracted("482910", "Messages"),
            OtpExtractor.extract("Google", "G-482910 is your Google verification code.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Extracted("918273", "Messages"),
            OtpExtractor.extract("Chase", "Chase: Your one-time security code is 918-273. Do not share this code.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Extracted("304912", "Messages"),
            OtpExtractor.extract("Apple", "Your Apple Account Code is: 304 912. Don't share it with anyone.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Extracted("84729104", "Messages"),
            OtpExtractor.extract("GitHub", "Use 84729104 to verify your GitHub sign-in.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Extracted("A7K9M2", "Messages"),
            OtpExtractor.extract("Stripe", "Your verification code is A7K9M2", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Extracted("123456", "Messages"),
            OtpExtractor.extract("Instagram", "123 456 is your Instagram code. Don't share it.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Extracted("123456", "Messages"),
            OtpExtractor.extract("WhatsApp", "Your WhatsApp code: 123-456. Don't share this code with others", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Extracted("123456", "Messages"),
            OtpExtractor.extract("Signal", "Your Signal code: 123456", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Extracted("12345", "Messages"),
            OtpExtractor.extract("Telegram", "Telegram code: 12345", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Extracted("482910", "Messages"),
            OtpExtractor.extract("Bank", "Your code is 482910", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Extracted("1234567", "Messages"),
            OtpExtractor.extract("Microsoft", "Your Microsoft account code is 1234567", "Messages")
        )
    }

    @Test
    fun explicitTitleOtpBeatsUnrelatedBodyNumber() {
        assertEquals(
            OtpExtractionResult.Extracted("482910", "Messages"),
            OtpExtractor.extract("Your login code is 482910", "For assistance, text HELP to 22395.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Extracted("482910", "Messages"),
            OtpExtractor.extract("482910 is your one-time passcode", "For assistance, text HELP to 22395.", "Messages")
        )
    }

    @Test
    fun titleOnlyOtpNeverLeaksTitleAsSource() {
        assertEquals(
            OtpExtractionResult.Extracted("123456", "Messages"),
            OtpExtractor.extract("Your verification code is 123456", "", "Messages")
        )
    }

    @Test
    fun numericSenderShortcodeInTitleDoesNotShadowBodyOtp() {
        assertEquals(
            OtpExtractionResult.Extracted("482910", "Messages"),
            OtpExtractor.extract("123456", "Use 482910 to verify your identity.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Extracted("84729104", "Messages"),
            OtpExtractor.extract("22395", "Use 84729104 to verify your GitHub sign-in.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Extracted("849201", "Messages"),
            OtpExtractor.extract("729725", "PayPal: Use 849201 to verify your login.", "Messages")
        )
    }

    @Test
    fun preservesMixedAlphanumericCodesWithoutTruncation() {
        assertEquals(
            OtpExtractionResult.Extracted("A123456B", "Messages"),
            OtpExtractor.extract("Auth", "Use A123456B to verify your login.", "Messages")
        )
    }

    @Test
    fun ignoresNonOtpMessagesOutgoingAndNonAuthCodePhrases() {
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Mom", "See you at 1234 Main St around 6pm!", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Bank", "You: Your verification code is 482910", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Chase", "Purchase of $1245.00 on card ending in 4242.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("UPS", "Your order 998877 will arrive in 2026.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Shipping", "Your ZIP code is 90210.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Store", "Use discount code 654321 at checkout.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Bank", "Enter ZIP code 90210 to verify your address.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Store", "Use promo code SAVE20 to confirm your order.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Store", "Apply discount code 654321 to confirm checkout.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Bank", "Your ZIP code is: 90210. Tap to confirm your address.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Store", "Use 654321 as your discount code to confirm your order.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Store", "Use promo code 'SAVE20' to confirm your order.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Bank", "Enter your ZIP code (90210) to verify your address.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Friend", "Don't share your address, 1234 Main Street.", "Messages")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Chase", "Never share your PIN with anyone. Transfer ref 739201 received.", "Messages")
        )
    }

    @Test
    fun ignoresCardEndingAndPhoneNumberWhenRealOtpAlsoPresent() {
        assertEquals(
            OtpExtractionResult.Extracted("551920", "Messages"),
            OtpExtractor.extract(
                "Citi",
                "Security code for card ending in 4242 is 551920. Questions? Call 800-555-0199.",
                "Messages"
            )
        )
    }

    @Test
    fun detectsAndroidSensitiveNotificationRedaction() {
        assertEquals(
            OtpExtractionResult.Redacted("Messages"),
            OtpExtractor.extract("Chase", "Sensitive notification content hidden", "Messages")
        )
    }

    @Test
    fun deduplicatorReleasesOnFailureAndScopesPerPairing() {
        var now = 1_000L
        val dedup = OtpDeduplicator(windowMillis = 90_000L) { now }
        assertTrue(dedup.tryBegin("pair-1", "482910", "Messages"))
        assertFalse(dedup.tryBegin("pair-1", "482910", "Messages"))
        // Failed delivery releases the digest so a retry can proceed immediately.
        dedup.markFailed("pair-1", "482910", "Messages")
        assertTrue(dedup.tryBegin("pair-1", "482910", "Messages"))
        dedup.markDelivered("pair-1", "482910", "Messages")
        assertFalse(dedup.tryBegin("pair-1", "482910", "Messages"))
        // Different pairing ID is not blocked by an older pairing's delivery.
        assertTrue(dedup.tryBegin("pair-2", "482910", "Messages"))
        dedup.markDelivered("pair-2", "482910", "Messages")
        now += 91_000L
        assertTrue(dedup.tryBegin("pair-1", "482910", "Messages"))
    }
}
