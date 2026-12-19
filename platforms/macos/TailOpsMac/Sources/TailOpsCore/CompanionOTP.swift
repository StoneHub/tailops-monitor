import CryptoKit
import Foundation

public struct TailOpsCompanionConfiguration: Codable, Equatable, Sendable {
    public static let defaultPort = 39118

    public var isEnabled: Bool
    public var port: Int
    public var pairingID: String?
    public var deviceName: String
    public var copyNotificationsEnabled: Bool

    public init(
        isEnabled: Bool = false,
        port: Int = defaultPort,
        pairingID: String? = nil,
        deviceName: String = "Android Companion",
        copyNotificationsEnabled: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.port = port
        self.pairingID = pairingID
        self.deviceName = deviceName
        self.copyNotificationsEnabled = copyNotificationsEnabled
    }

    public var isPaired: Bool {
        guard let pairingID else { return false }
        return !pairingID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Non-secret metadata about the most recent accepted companion event.
/// Never stores the verification code itself.
public struct TailOpsCompanionLastEvent: Codable, Equatable, Sendable {
    public let kind: String
    public let source: String
    public let isTest: Bool
    public let receivedAt: Date

    public init(kind: String, source: String, isTest: Bool, receivedAt: Date) {
        self.kind = kind
        self.source = source
        self.isTest = isTest
        self.receivedAt = receivedAt
    }
}

public struct TailOpsCompanionReplayRecord: Codable, Equatable, Sendable {
    public let messageID: String
    public let expiresAt: Date

    public init(messageID: String, expiresAt: Date) {
        self.messageID = messageID
        self.expiresAt = expiresAt
    }
}

public struct TailOpsCompanionEnvelope: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let pairingID: String
    public let nonce: String
    public let ciphertext: String

    public init(version: Int = currentVersion, pairingID: String, nonce: String, ciphertext: String) {
        self.version = version
        self.pairingID = pairingID
        self.nonce = nonce
        self.ciphertext = ciphertext
    }
}

public struct TailOpsCompanionEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case otp
        case ping
    }

    public let kind: Kind
    public let messageID: String
    public let code: String?
    public let source: String?
    public let isTest: Bool?
    public let sentAt: Date
    public let expiresAt: Date

    public init(
        kind: Kind,
        messageID: String,
        code: String? = nil,
        source: String? = nil,
        isTest: Bool? = nil,
        sentAt: Date,
        expiresAt: Date
    ) {
        self.kind = kind
        self.messageID = messageID
        self.code = code
        self.source = source
        self.isTest = isTest
        self.sentAt = sentAt
        self.expiresAt = expiresAt
    }
}

public struct TailOpsCompanionAcknowledgement: Codable, Equatable, Sendable {
    public let accepted: Bool
    public let messageID: String
    public let kind: String
    public let receivedAt: Date

    public init(accepted: Bool = true, messageID: String, kind: String, receivedAt: Date) {
        self.accepted = accepted
        self.messageID = messageID
        self.kind = kind
        self.receivedAt = receivedAt
    }
}

public enum TailOpsCompanionCryptoError: Error, Equatable, Sendable {
    case invalidSecret
    case invalidNonce
    case invalidCiphertext
    case unsupportedVersion
    case authenticationFailed
}

public enum TailOpsCompanionCrypto {
    public static let keyByteCount = 32
    public static let nonceByteCount = 12
    public static let tagByteCount = 16

    public static func generateSecret() -> String {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { base64URLEncode(Data($0)) }
    }

    public static func decodeSecret(_ base64URL: String) throws -> SymmetricKey {
        guard let raw = base64URLDecode(base64URL), raw.count == keyByteCount else {
            throw TailOpsCompanionCryptoError.invalidSecret
        }
        return SymmetricKey(data: raw)
    }

    public static func associatedData(version: Int, pairingID: String, nonce: String) -> Data {
        Data("tailops-companion-v\(version)\0\(pairingID)\0\(nonce)".utf8)
    }

    public static func seal(
        event: TailOpsCompanionEvent,
        pairingID: String,
        secret: String,
        nonceBytes: Data? = nil
    ) throws -> TailOpsCompanionEnvelope {
        let key = try decodeSecret(secret)
        let nonce: AES.GCM.Nonce
        if let nonceBytes {
            guard nonceBytes.count == nonceByteCount else {
                throw TailOpsCompanionCryptoError.invalidNonce
            }
            nonce = try AES.GCM.Nonce(data: nonceBytes)
        } else {
            nonce = AES.GCM.Nonce()
        }

        let nonceString = base64URLEncode(Data(nonce))
        let aad = associatedData(
            version: TailOpsCompanionEnvelope.currentVersion,
            pairingID: pairingID,
            nonce: nonceString
        )
        let plaintext = try companionJSONEncoder().encode(event)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        let combined = Data(sealed.ciphertext) + Data(sealed.tag)

        return TailOpsCompanionEnvelope(
            version: TailOpsCompanionEnvelope.currentVersion,
            pairingID: pairingID,
            nonce: nonceString,
            ciphertext: base64URLEncode(combined)
        )
    }

    public static func open(
        envelope: TailOpsCompanionEnvelope,
        secret: String
    ) throws -> TailOpsCompanionEvent {
        guard envelope.version == TailOpsCompanionEnvelope.currentVersion else {
            throw TailOpsCompanionCryptoError.unsupportedVersion
        }
        let key = try decodeSecret(secret)
        guard let nonceData = base64URLDecode(envelope.nonce),
              nonceData.count == nonceByteCount,
              let nonce = try? AES.GCM.Nonce(data: nonceData)
        else {
            throw TailOpsCompanionCryptoError.invalidNonce
        }
        guard let combined = base64URLDecode(envelope.ciphertext),
              combined.count > tagByteCount
        else {
            throw TailOpsCompanionCryptoError.invalidCiphertext
        }

        let ciphertext = combined.prefix(combined.count - tagByteCount)
        let tag = combined.suffix(tagByteCount)
        let aad = associatedData(
            version: envelope.version,
            pairingID: envelope.pairingID,
            nonce: envelope.nonce
        )

        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            plaintext = try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw TailOpsCompanionCryptoError.authenticationFailed
        }

        return try companionJSONDecoder().decode(TailOpsCompanionEvent.self, from: plaintext)
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ text: String) -> Data? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("+"),
              !trimmed.contains("/"),
              !trimmed.contains("=")
        else { return nil }
        var standard = trimmed
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = standard.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            standard += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: standard)
    }

    public static func companionJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static func companionJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = parseISO8601Date(string) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date: \(string)"
            )
        }
        return decoder
    }

    private static func parseISO8601Date(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: value)
    }
}

public enum TailOpsCompanionOTPValidator {
    public static let minLength = 4
    public static let maxLength = 12

    public static func isValidCode(_ code: String) -> Bool {
        let scalars = code.unicodeScalars
        guard (minLength...maxLength).contains(scalars.count) else { return false }
        var hasDigit = false
        for scalar in scalars {
            let value = scalar.value
            let isDigit = (48...57).contains(value)
            let isUpper = (65...90).contains(value)
            let isLower = (97...122).contains(value)
            guard isDigit || isUpper || isLower else { return false }
            if isDigit { hasDigit = true }
        }
        return hasDigit
    }
}

public struct TailOpsCompanionPairingPayload: Equatable, Sendable {
    public let version: Int
    public let pairingID: String
    public let host: String
    public let port: Int
    public let name: String
    public let secret: String

    public init(
        version: Int = TailOpsCompanionEnvelope.currentVersion,
        pairingID: String,
        host: String,
        port: Int,
        name: String,
        secret: String
    ) {
        self.version = version
        self.pairingID = pairingID
        self.host = host
        self.port = port
        self.name = name
        self.secret = secret
    }

    public func makeURL() -> URL? {
        var components = URLComponents()
        components.scheme = "tailops"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "v", value: String(version)),
            URLQueryItem(name: "id", value: pairingID),
            URLQueryItem(name: "host", value: host),
            URLQueryItem(name: "port", value: String(port)),
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "secret", value: secret)
        ]
        return components.url
    }

    public static func parse(_ raw: String) -> TailOpsCompanionPairingPayload? {
        guard let components = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "tailops",
              components.host?.lowercased() == "pair",
              let items = components.queryItems
        else { return nil }

        let values = Dictionary(items.compactMap { item -> (String, String)? in
            guard let value = item.value else { return nil }
            return (item.name, value)
        }, uniquingKeysWith: { _, latest in latest })

        guard let versionText = values["v"],
              let version = Int(versionText),
              version == TailOpsCompanionEnvelope.currentVersion,
              let pairingID = values["id"], UUID(uuidString: pairingID) != nil,
              let host = values["host"]?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty,
              let portText = values["port"], let port = Int(portText), (1...65535).contains(port),
              let secret = values["secret"], (try? TailOpsCompanionCrypto.decodeSecret(secret)) != nil
        else { return nil }

        let name = values["name"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return TailOpsCompanionPairingPayload(
            version: version,
            pairingID: pairingID,
            host: host,
            port: port,
            name: (name?.isEmpty == false ? name! : host),
            secret: secret
        )
    }
}
