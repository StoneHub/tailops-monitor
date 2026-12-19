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
    fun extractsCommonSmsAndRcsOtpFormats() {
        assertEquals(
            OtpExtractionResult.Extracted("482910", "Google"),
            OtpExtractor.extract("Google", "G-482910 is your Google verification code.")
        )
        assertEquals(
            OtpExtractionResult.Extracted("918273", "Chase"),
            OtpExtractor.extract("Chase", "Chase: Your one-time security code is 918-273. Do not share this code.")
        )
        assertEquals(
            OtpExtractionResult.Extracted("304912", "Apple"),
            OtpExtractor.extract("Apple", "Your Apple Account Code is: 304 912. Don't share it with anyone.")
        )
        assertEquals(
            OtpExtractionResult.Extracted("84729104", "GitHub"),
            OtpExtractor.extract("GitHub", "Use 84729104 to verify your GitHub sign-in.")
        )
        assertEquals(
            OtpExtractionResult.Extracted("A7K9M2", "Stripe"),
            OtpExtractor.extract("Stripe", "Your verification code is A7K9M2")
        )
    }

    @Test
    fun ignoresNonOtpMessagesOutgoingAndFalsePositives() {
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Mom", "See you at 1234 Main St around 6pm!")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Bank", "You: Your verification code is 482910")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("Chase", "Purchase of $1245.00 on card ending in 4242.")
        )
        assertEquals(
            OtpExtractionResult.Ignored,
            OtpExtractor.extract("UPS", "Your order 998877 will arrive in 2026.")
        )
    }

    @Test
    fun ignoresCardEndingAndPhoneNumberWhenRealOtpAlsoPresent() {
        assertEquals(
            OtpExtractionResult.Extracted("551920", "Citi"),
            OtpExtractor.extract(
                "Citi",
                "Security code for card ending in 4242 is 551920. Questions? Call 800-555-0199."
            )
        )
    }

    @Test
    fun detectsAndroidSensitiveNotificationRedaction() {
        assertEquals(
            OtpExtractionResult.Redacted("Messages"),
            OtpExtractor.extract("Messages", "Sensitive notification content hidden")
        )
    }

    @Test
    fun deduplicatorSuppressesRepeatsWithinWindow() {
        var now = 1_000L
        val dedup = OtpDeduplicator(windowMillis = 90_000L) { now }
        assertTrue(dedup.shouldProcess("482910", "Chase"))
        assertFalse(dedup.shouldProcess("482910", "Chase"))
        assertTrue(dedup.shouldProcess("999111", "Chase"))
        now += 91_000L
        assertTrue(dedup.shouldProcess("482910", "Chase"))
    }
}
