import Foundation
import XCTest
@testable import TailOpsCore

final class CompanionOTPTests: XCTestCase {
    // Deterministic 32-byte key (0x00..0x1f) and 12-byte nonce (0x10..0x1b) shared with Android tests.
    static let goldenSecret = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
    static let goldenNonceBytes = Data([0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x1B])
    static let goldenPairingID = "11111111-2222-4333-8444-555555555555"
    static let goldenMessageID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"

    static let goldenExpectedCiphertext = "Btz7eS2sGInoQTAvNkhZcftyK3ZrqyXUlLiWRWR2Zuti3nozxItf2ioGqmu6qSkoI-ZlX8HiKqbZbU4TyePWHmDUHUgg0G8WV6JaiqjjxJxQ3OHeB_o3c8TSGj2P5YJ0HWYv15_IGfMMJOUQDx7_qjGujAuN2pya05u-hhrXnX6_7-ZVE4y1ogOVvPGO-XZIghNZcGfsn9CW7nq9tsXdceb7rT7hjePCnlArmdNZDynLFpgejHG-Nqfk3pwZOhMLjP0"

    func testSealAndOpenRoundTrip() throws {
        let secret = TailOpsCompanionCrypto.generateSecret()
        let sentAt = Date(timeIntervalSince1970: 1_800_000_000)
        let event = TailOpsCompanionEvent(
            kind: .otp,
            messageID: Self.goldenMessageID,
            code: "482910",
            source: "Messages",
            isTest: false,
            sentAt: sentAt,
            expiresAt: sentAt.addingTimeInterval(90)
        )

        let envelope = try TailOpsCompanionCrypto.seal(
            event: event,
            pairingID: Self.goldenPairingID,
            secret: secret
        )
        let opened = try TailOpsCompanionCrypto.open(envelope: envelope, secret: secret)
        XCTAssertEqual(opened, event)
    }

    func testDeterministicGoldenVectorMatchesCrossPlatformContract() throws {
        let sentAt = Date(timeIntervalSince1970: 1_800_000_000)
        let event = TailOpsCompanionEvent(
            kind: .otp,
            messageID: Self.goldenMessageID,
            code: "482910",
            source: "Bank",
            isTest: true,
            sentAt: sentAt,
            expiresAt: sentAt.addingTimeInterval(90)
        )
        let envelope = try TailOpsCompanionCrypto.seal(
            event: event,
            pairingID: Self.goldenPairingID,
            secret: Self.goldenSecret,
            nonceBytes: Self.goldenNonceBytes
        )

        XCTAssertEqual(envelope.version, 1)
        XCTAssertEqual(envelope.pairingID, Self.goldenPairingID)
        XCTAssertEqual(envelope.nonce, "EBESExQVFhcYGRob")
        XCTAssertEqual(envelope.ciphertext, Self.goldenExpectedCiphertext)

        let opened = try TailOpsCompanionCrypto.open(envelope: envelope, secret: Self.goldenSecret)
        XCTAssertEqual(opened, event)
    }

    func testTamperedEnvelopeAndWrongSecretFailAuthentication() throws {
        let secret = TailOpsCompanionCrypto.generateSecret()
        let wrongSecret = TailOpsCompanionCrypto.generateSecret()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let event = TailOpsCompanionEvent(
            kind: .otp,
            messageID: Self.goldenMessageID,
            code: "839201",
            source: "Messages",
            isTest: false,
            sentAt: now,
            expiresAt: now.addingTimeInterval(60)
        )
        let envelope = try TailOpsCompanionCrypto.seal(
            event: event,
            pairingID: Self.goldenPairingID,
            secret: secret
        )

        XCTAssertThrowsError(try TailOpsCompanionCrypto.open(envelope: envelope, secret: wrongSecret)) { error in
            XCTAssertEqual(error as? TailOpsCompanionCryptoError, .authenticationFailed)
        }

        let tamperedPairing = TailOpsCompanionEnvelope(
            version: envelope.version,
            pairingID: "99999999-2222-4333-8444-555555555555",
            nonce: envelope.nonce,
            ciphertext: envelope.ciphertext
        )
        XCTAssertThrowsError(try TailOpsCompanionCrypto.open(envelope: tamperedPairing, secret: secret)) { error in
            XCTAssertEqual(error as? TailOpsCompanionCryptoError, .authenticationFailed)
        }

        let wrongVersion = TailOpsCompanionEnvelope(
            version: 2,
            pairingID: envelope.pairingID,
            nonce: envelope.nonce,
            ciphertext: envelope.ciphertext
        )
        XCTAssertThrowsError(try TailOpsCompanionCrypto.open(envelope: wrongVersion, secret: secret)) { error in
            XCTAssertEqual(error as? TailOpsCompanionCryptoError, .unsupportedVersion)
        }
    }

    func testOTPValidatorAcceptsValidAndRejectsInvalidCodes() {
        XCTAssertTrue(TailOpsCompanionOTPValidator.isValidCode("1234"))
        XCTAssertTrue(TailOpsCompanionOTPValidator.isValidCode("482910"))
        XCTAssertTrue(TailOpsCompanionOTPValidator.isValidCode("G123456"))
        XCTAssertTrue(TailOpsCompanionOTPValidator.isValidCode("A1B2C3D4"))
        XCTAssertTrue(TailOpsCompanionOTPValidator.isValidCode("123456789012"))

        XCTAssertFalse(TailOpsCompanionOTPValidator.isValidCode("123"))
        XCTAssertFalse(TailOpsCompanionOTPValidator.isValidCode("1234567890123"))
        XCTAssertFalse(TailOpsCompanionOTPValidator.isValidCode("ABCDEF"))
        XCTAssertFalse(TailOpsCompanionOTPValidator.isValidCode("123-456"))
        XCTAssertFalse(TailOpsCompanionOTPValidator.isValidCode("123 456"))
        XCTAssertFalse(TailOpsCompanionOTPValidator.isValidCode(""))
    }

    func testPairingPayloadURLRoundTripAndValidation() {
        let payload = TailOpsCompanionPairingPayload(
            pairingID: Self.goldenPairingID,
            host: "100.88.12.34",
            port: TailOpsCompanionConfiguration.defaultPort,
            name: "MacBook Pro",
            secret: Self.goldenSecret
        )
        let url = payload.makeURL()
        XCTAssertNotNil(url)
        XCTAssertEqual(TailOpsCompanionPairingPayload.parse(url!.absoluteString), payload)

        XCTAssertNil(TailOpsCompanionPairingPayload.parse("https://example.com/pair"))
        XCTAssertNil(TailOpsCompanionPairingPayload.parse("tailops://pair?v=2&id=\(Self.goldenPairingID)&host=100.64.0.1&port=39118&secret=\(Self.goldenSecret)"))
        XCTAssertNil(TailOpsCompanionPairingPayload.parse("tailops://pair?v=1&id=not-a-uuid&host=100.64.0.1&port=39118&secret=\(Self.goldenSecret)"))
        XCTAssertNil(TailOpsCompanionPairingPayload.parse("tailops://pair?v=1&id=\(Self.goldenPairingID)&host=100.64.0.1&port=0&secret=\(Self.goldenSecret)"))
        XCTAssertNil(TailOpsCompanionPairingPayload.parse("tailops://pair?v=1&id=\(Self.goldenPairingID)&host=100.64.0.1&port=39118&secret=too-short"))
    }
}
