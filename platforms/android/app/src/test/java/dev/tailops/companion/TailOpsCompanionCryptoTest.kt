package dev.tailops.companion

import dev.tailops.companion.protocol.CompanionEnvelope
import dev.tailops.companion.protocol.CompanionEvent
import dev.tailops.companion.protocol.CompanionEventKind
import dev.tailops.companion.protocol.CompanionPairingPayload
import dev.tailops.companion.protocol.TailOpsCompanionCrypto
import dev.tailops.companion.protocol.TailnetAddressValidator
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant
import javax.crypto.AEADBadTagException

class TailOpsCompanionCryptoTest {
    companion object {
        // Shared deterministic vector matching Swift CompanionOTPTests.
        const val GOLDEN_SECRET = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
        val GOLDEN_NONCE = byteArrayOf(0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x1B)
        const val GOLDEN_PAIRING_ID = "11111111-2222-4333-8444-555555555555"
        const val GOLDEN_MESSAGE_ID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        const val GOLDEN_EXPECTED_CIPHERTEXT =
            "Btz7eS2sGInoQTAvNkhZcftyK3ZrqyXUlLiWRWR2Zuti3nozxItf2ioGqmu6qSkoI-ZlX8HiKqbZbU4TyePWHmDUHUgg0G8WV6JaiqjjxJxQ3OHeB_o3c8TSGj2P5YJ0HWYv15_IGfMMJOUQDx7_qjGujAuN2pya05u-hhrXnX6_7-ZVE4y1ogOVvPGO-XZIghNZcGfsn9CW7nq9tsXdceb7rT7hjePCnlArmdNZDynLFpgejHG-Nqfk3pwZOhMLjP0"
    }

    @Test
    fun sealAndOpenRoundTrip() {
        val sentAt = Instant.ofEpochSecond(1_800_000_000L)
        val event = CompanionEvent(
            kind = CompanionEventKind.OTP,
            messageID = GOLDEN_MESSAGE_ID,
            code = "482910",
            source = "Bank",
            isTest = true,
            sentAt = sentAt,
            expiresAt = sentAt.plusSeconds(90)
        )
        val envelope = TailOpsCompanionCrypto.seal(
            event = event,
            pairingID = GOLDEN_PAIRING_ID,
            secret = GOLDEN_SECRET,
            nonceBytes = GOLDEN_NONCE
        )
        assertEquals(1, envelope.version)
        assertEquals(GOLDEN_PAIRING_ID, envelope.pairingID)
        assertEquals("EBESExQVFhcYGRob", envelope.nonce)
        assertEquals(GOLDEN_EXPECTED_CIPHERTEXT, envelope.ciphertext)

        val roundTrip = CompanionEnvelope.fromJsonString(envelope.toJsonString())
        assertEquals(envelope, roundTrip)

        val opened = TailOpsCompanionCrypto.open(roundTrip, GOLDEN_SECRET)
        assertEquals(event, opened)
    }

    @Test(expected = AEADBadTagException::class)
    fun tamperedPairingIdFailsAuthentication() {
        val sentAt = Instant.ofEpochSecond(1_800_000_000L)
        val event = CompanionEvent(
            kind = CompanionEventKind.OTP,
            messageID = GOLDEN_MESSAGE_ID,
            code = "482910",
            source = "Messages",
            isTest = false,
            sentAt = sentAt,
            expiresAt = sentAt.plusSeconds(60)
        )
        val envelope = TailOpsCompanionCrypto.seal(event, GOLDEN_PAIRING_ID, GOLDEN_SECRET)
        val tampered = envelope.copy(pairingID = "99999999-2222-4333-8444-555555555555")
        TailOpsCompanionCrypto.open(tampered, GOLDEN_SECRET)
    }

    @Test
    fun pairingPayloadValidationAcceptsOnlyTailnetHosts() {
        val validUrl =
            "tailops://pair?v=1&id=$GOLDEN_PAIRING_ID&host=100.88.12.34&port=39118&name=MacBook%20Pro&secret=$GOLDEN_SECRET"
        val parsed = CompanionPairingPayload.parse(validUrl)
        assertNotNull(parsed)
        assertEquals("100.88.12.34", parsed!!.host)
        assertEquals("MacBook Pro", parsed.name)
        assertEquals(39118, parsed.port)

        val magicDnsUrl =
            "tailops://pair?v=1&id=$GOLDEN_PAIRING_ID&host=macbook.tail1234.ts.net&port=39118&secret=$GOLDEN_SECRET"
        assertNotNull(CompanionPairingPayload.parse(magicDnsUrl))

        val ipv6Url =
            "tailops://pair?v=1&id=$GOLDEN_PAIRING_ID&host=fd7a%3A115c%3Aa1e0%3A%3A1&port=39118&secret=$GOLDEN_SECRET"
        assertNotNull(CompanionPairingPayload.parse(ipv6Url))

        // Reject public / LAN / loopback hosts.
        assertNull(
            CompanionPairingPayload.parse(
                "tailops://pair?v=1&id=$GOLDEN_PAIRING_ID&host=192.168.1.10&port=39118&secret=$GOLDEN_SECRET"
            )
        )
        assertNull(
            CompanionPairingPayload.parse(
                "tailops://pair?v=1&id=$GOLDEN_PAIRING_ID&host=evil.example.com&port=39118&secret=$GOLDEN_SECRET"
            )
        )
        assertNull(
            CompanionPairingPayload.parse(
                "tailops://pair?v=1&id=$GOLDEN_PAIRING_ID&host=127.0.0.1&port=39118&secret=$GOLDEN_SECRET"
            )
        )
    }

    @Test
    fun tailnetAddressValidatorBoundaries() {
        assertTrue(TailnetAddressValidator.isTailnetHost("100.64.0.1"))
        assertTrue(TailnetAddressValidator.isTailnetHost("100.127.255.254"))
        assertTrue(TailnetAddressValidator.isTailnetHost("fd7a:115c:a1e0::2a"))
        assertTrue(TailnetAddressValidator.isTailnetHost("mac.tailnet-abc.ts.net"))

        assertFalse(TailnetAddressValidator.isTailnetHost("100.63.255.255"))
        assertFalse(TailnetAddressValidator.isTailnetHost("100.128.0.1"))
        assertFalse(TailnetAddressValidator.isTailnetHost("192.168.1.5"))
        assertFalse(TailnetAddressValidator.isTailnetHost("10.0.0.1"))
        assertFalse(TailnetAddressValidator.isTailnetHost("fe80::1"))
        assertFalse(TailnetAddressValidator.isTailnetHost("ts.net"))
        assertFalse(TailnetAddressValidator.isTailnetHost("bad.ts.net/path"))
    }

    @Test
    fun distinguishesTailscaleVpnFromGenericCgnatVpn() {
        val cgnatAddr = java.net.InetAddress.getByName("100.64.10.2")
        val ulaAddr = java.net.InetAddress.getByName("fd7a:115c:a1e0::1234")
        val magicDns = java.net.InetAddress.getByName("100.100.100.100")
        val publicDns = java.net.InetAddress.getByName("8.8.8.8")
        val lanAddr = java.net.InetAddress.getByName("10.8.0.2")

        assertTrue(
            TailnetAddressValidator.isTailscaleVpnLink(
                linkAddresses = listOf(cgnatAddr, ulaAddr),
                dnsServers = listOf(publicDns),
                domains = null
            )
        )
        assertTrue(
            TailnetAddressValidator.isTailscaleVpnLink(
                linkAddresses = listOf(cgnatAddr),
                dnsServers = listOf(magicDns),
                domains = null
            )
        )
        assertTrue(
            TailnetAddressValidator.isTailscaleVpnLink(
                linkAddresses = listOf(cgnatAddr),
                dnsServers = listOf(publicDns),
                domains = "tail1234.ts.net"
            )
        )
        // Generic VPN using CGNAT without any Tailscale marker must fail closed.
        assertFalse(
            TailnetAddressValidator.isTailscaleVpnLink(
                linkAddresses = listOf(cgnatAddr),
                dnsServers = listOf(publicDns),
                domains = "corp.internal"
            )
        )
        // Non-tailnet link address fails closed even if DNS looks spoofed.
        assertFalse(
            TailnetAddressValidator.isTailscaleVpnLink(
                linkAddresses = listOf(lanAddr),
                dnsServers = listOf(magicDns),
                domains = "tail1234.ts.net"
            )
        )
    }
}
