import Foundation
import XCTest
@testable import TailOpsCore
@testable import TailOpsMacViews
@testable import TailOpsShared

final class TailOpsCompanionReceiverTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let pairingID = "11111111-2222-4333-8444-555555555555"
    private let secret = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

    func testValidOTPCopiesToClipboardNotifiesAndNeverPersistsCode() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharedSnapshotStore(baseURLs: [root])
        try store.saveCompanionConfiguration(
            TailOpsCompanionConfiguration(
                isEnabled: true,
                port: 39118,
                pairingID: pairingID,
                copyNotificationsEnabled: true
            )
        )

        let recorder = CaptureBox()
        let service = TailOpsCompanionReceiverService(
            store: store,
            secretStore: InMemoryCompanionSecretStore(secrets: [pairingID: secret]),
            clipboardWriter: { recorder.clipboardValues.append($0); return true },
            notifier: { source, isTest in recorder.notifications.append((source, isTest)) }
        )

        let event = TailOpsCompanionEvent(
            kind: .otp,
            messageID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            code: "482910",
            source: "Chase\u{0000}\nBank",
            isTest: false,
            sentAt: now,
            expiresAt: now.addingTimeInterval(90)
        )
        let ack = try service.accept(try makeRequest(event: event), now: now)

        XCTAssertTrue(ack.accepted)
        XCTAssertEqual(ack.messageID, event.messageID)
        XCTAssertEqual(ack.kind, "otp")
        XCTAssertEqual(recorder.clipboardValues, ["482910"])
        XCTAssertEqual(recorder.notifications.count, 1)
        XCTAssertEqual(recorder.notifications[0].0, "ChaseBank")
        XCTAssertEqual(recorder.notifications[0].1, false)

        let lastEvent = try XCTUnwrap(try store.loadCompanionLastEvent())
        XCTAssertEqual(lastEvent.kind, "otp")
        XCTAssertEqual(lastEvent.source, "ChaseBank")
        XCTAssertFalse(lastEvent.isTest)

        // Verify the OTP code itself is never written to any file in the shared store.
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("482910"), "Secret OTP code leaked into \(file.lastPathComponent)")
        }
    }

    func testFailedClipboardWriteRejectsAndDoesNotRecordReplayOrNotify() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharedSnapshotStore(baseURLs: [root])
        try store.saveCompanionConfiguration(
            TailOpsCompanionConfiguration(
                isEnabled: true,
                port: 39118,
                pairingID: pairingID,
                copyNotificationsEnabled: true
            )
        )
        let recorder = CaptureBox()
        let shouldSucceed = TestToggle(succeed: false)
        let service = TailOpsCompanionReceiverService(
            store: store,
            secretStore: InMemoryCompanionSecretStore(secrets: [pairingID: secret]),
            clipboardWriter: { code in
                guard shouldSucceed.isEnabled else { return false }
                recorder.clipboardValues.append(code)
                return true
            },
            notifier: { source, isTest in recorder.notifications.append((source, isTest)) }
        )

        let event = TailOpsCompanionEvent(
            kind: .otp,
            messageID: "dddddddd-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            code: "482910",
            source: "Messages",
            isTest: false,
            sentAt: now,
            expiresAt: now.addingTimeInterval(60)
        )
        let req = try makeRequest(event: event)
        XCTAssertThrowsError(try service.accept(req, now: now)) { error in
            XCTAssertEqual(error as? TailOpsCompanionReceiverError, .clipboardUnavailable)
        }
        XCTAssertTrue(recorder.notifications.isEmpty)
        XCTAssertTrue(try store.loadCompanionReplayRecords(at: now).isEmpty)
        XCTAssertNil(try store.loadCompanionLastEvent())

        // Retry of the same messageID must succeed after rollback once the clipboard is available.
        shouldSucceed.isEnabled = true
        let ack = try service.accept(req, now: now)
        XCTAssertTrue(ack.accepted)
        XCTAssertEqual(recorder.clipboardValues, ["482910"])
    }

    func testNotificationSaysTheCodeIsReadyToPasteWithoutShowingIt() {
        let real = TailOpsCompanionReceiverService.notificationText(source: "Chase", isTest: false)
        XCTAssertEqual(real.title, "Code ready to paste")
        XCTAssertEqual(real.body, "From Chase. Press ⌘V.")
        XCTAssertEqual(
            TailOpsCompanionReceiverService.notificationText(source: "Chase", isTest: true).title,
            "Test code ready to paste"
        )
    }

    @MainActor
    func testSettingsModelReportsWhenMacOSBlocksNotifications() async {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharedSnapshotStore(baseURLs: [root])
        let permission = TestToggle(succeed: false)
        let model = TailOpsCompanionSettingsModel(
            store: store,
            secretStore: InMemoryCompanionSecretStore(secrets: [:]),
            tailnetStore: store,
            checkNotificationsBlocked: { !permission.isEnabled }
        )

        await model.refreshNotificationPermission()
        XCTAssertTrue(model.notificationsBlocked)

        permission.isEnabled = true
        await model.refreshNotificationPermission()
        XCTAssertFalse(model.notificationsBlocked)
    }

    func testThrowingReplayStorePreventsClipboardDelivery() throws {
        let recorder = CaptureBox()
        let failingStore = ThrowingReplayCompanionStore(
            configuration: TailOpsCompanionConfiguration(
                isEnabled: true,
                port: 39118,
                pairingID: pairingID,
                copyNotificationsEnabled: true
            )
        )
        let service = TailOpsCompanionReceiverService(
            store: failingStore,
            secretStore: InMemoryCompanionSecretStore(secrets: [pairingID: secret]),
            clipboardWriter: { recorder.clipboardValues.append($0); return true },
            notifier: { source, isTest in recorder.notifications.append((source, isTest)) }
        )
        let event = TailOpsCompanionEvent(
            kind: .otp,
            messageID: "eeeeeeee-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            code: "482910",
            source: "Messages",
            isTest: false,
            sentAt: now,
            expiresAt: now.addingTimeInterval(60)
        )

        XCTAssertThrowsError(try service.accept(try makeRequest(event: event), now: now))
        XCTAssertTrue(recorder.clipboardValues.isEmpty)
        XCTAssertTrue(recorder.notifications.isEmpty)
    }

    func testReplayIsRejected() throws {
        let (service, root, recorder) = try makeConfiguredService()
        defer { try? FileManager.default.removeItem(at: root) }

        let event = TailOpsCompanionEvent(
            kind: .otp,
            messageID: "bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            code: "918273",
            source: "Messages",
            isTest: false,
            sentAt: now,
            expiresAt: now.addingTimeInterval(60)
        )
        let request = try makeRequest(event: event)
        _ = try service.accept(request, now: now)

        XCTAssertThrowsError(try service.accept(request, now: now)) { error in
            XCTAssertEqual(error as? TailOpsCompanionReceiverError, .replay)
        }
        XCTAssertEqual(recorder.clipboardValues, ["918273"])
    }

    func testPingDoesNotTouchClipboardOrNotifier() throws {
        let (service, root, recorder) = try makeConfiguredService()
        defer { try? FileManager.default.removeItem(at: root) }

        let ping = TailOpsCompanionEvent(
            kind: .ping,
            messageID: "cccccccc-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            source: "TailOps Android",
            isTest: true,
            sentAt: now,
            expiresAt: now.addingTimeInterval(60)
        )
        let ack = try service.accept(try makeRequest(event: ping), now: now)
        XCTAssertEqual(ack.kind, "ping")
        XCTAssertTrue(recorder.clipboardValues.isEmpty)
        XCTAssertTrue(recorder.notifications.isEmpty)
    }

    func testExpiredWrongKeyInvalidCodeAndDisabledAreRejected() throws {
        let (service, root, _) = try makeConfiguredService()
        defer { try? FileManager.default.removeItem(at: root) }

        let expired = TailOpsCompanionEvent(
            kind: .otp,
            messageID: UUID().uuidString.lowercased(),
            code: "123456",
            source: "Bank",
            isTest: false,
            sentAt: now.addingTimeInterval(-120),
            expiresAt: now.addingTimeInterval(-1)
        )
        XCTAssertThrowsError(try service.accept(try makeRequest(event: expired), now: now)) { error in
            XCTAssertEqual(error as? TailOpsCompanionReceiverError, .invalidTime)
        }

        let badCode = TailOpsCompanionEvent(
            kind: .otp,
            messageID: UUID().uuidString.lowercased(),
            code: "NOT-A-CODE",
            source: "Bank",
            isTest: false,
            sentAt: now,
            expiresAt: now.addingTimeInterval(60)
        )
        XCTAssertThrowsError(try service.accept(try makeRequest(event: badCode), now: now)) { error in
            XCTAssertEqual(error as? TailOpsCompanionReceiverError, .invalidPayload)
        }

        let valid = TailOpsCompanionEvent(
            kind: .otp,
            messageID: UUID().uuidString.lowercased(),
            code: "654321",
            source: "Bank",
            isTest: false,
            sentAt: now,
            expiresAt: now.addingTimeInterval(60)
        )
        let wrongKeyReq = try makeRequest(event: valid, secretOverride: TailOpsCompanionCrypto.generateSecret())
        XCTAssertThrowsError(try service.accept(wrongKeyReq, now: now)) { error in
            XCTAssertEqual(error as? TailOpsCompanionReceiverError, .unauthorized)
        }

        let store = SharedSnapshotStore(baseURLs: [root])
        try store.saveCompanionConfiguration(
            TailOpsCompanionConfiguration(isEnabled: false, port: 39118, pairingID: pairingID)
        )
        XCTAssertThrowsError(try service.accept(try makeRequest(event: valid), now: now)) { error in
            XCTAssertEqual(error as? TailOpsCompanionReceiverError, .disabled)
        }
    }

    func testStrictHTTPParserRejectsInvalidRequests() throws {
        let body = Data("{}".utf8)
        let wrongPath = Data("POST /wrong HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}".utf8)
        XCTAssertThrowsError(try TailOpsCompanionReceiverService.expectedRequestLength(wrongPath))

        let duplicateHeader = Data("POST /companion/v1/event HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}".utf8)
        XCTAssertThrowsError(try TailOpsCompanionReceiverService.expectedRequestLength(duplicateHeader))

        let chunked = Data("POST /companion/v1/event HTTP/1.1\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nContent-Length: \(body.count)\r\n\r\n{}".utf8)
        XCTAssertThrowsError(try TailOpsCompanionReceiverService.expectedRequestLength(chunked))

        let validWithCharset = Data("POST /companion/v1/event HTTP/1.1\r\nHost: 100.64.0.1:39118\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}".utf8)
        XCTAssertEqual(try TailOpsCompanionReceiverService.expectedRequestLength(validWithCharset), validWithCharset.count)
    }

    func testListenerParametersEnableLocalEndpointReuseForDualStackTailnetBinding() throws {
        let port = try XCTUnwrap(TailOpsCompanionReceiverService.port(from: 39118))
        let parameters = TailOpsCompanionReceiverService.listenerParameters(
            host: .init("100.64.0.75"),
            port: port
        )
        XCTAssertTrue(parameters.allowLocalEndpointReuse)
        XCTAssertEqual(parameters.requiredLocalEndpoint, .hostPort(host: .init("100.64.0.75"), port: port))
    }

    @MainActor
    func testSettingsModelGeneratesRotatesAndUnpairs() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharedSnapshotStore(baseURLs: [root])
        let secrets = InMemoryCompanionSecretStore(secrets: [:])
        let receiver = TailOpsCompanionReceiverService(store: store, secretStore: secrets)

        let model = TailOpsCompanionSettingsModel(
            store: store,
            secretStore: secrets,
            tailnetStore: store,
            receiver: receiver
        )

        XCTAssertFalse(model.configuration.isPaired)
        model.generateOrRotatePairing()
        let firstID = try XCTUnwrap(model.configuration.pairingID)
        XCTAssertTrue(model.configuration.isEnabled)
        XCTAssertNotNil(try secrets.secret(for: firstID))

        model.generateOrRotatePairing()
        let secondID = try XCTUnwrap(model.configuration.pairingID)
        XCTAssertNotEqual(firstID, secondID)
        XCTAssertNil(try secrets.secret(for: firstID))
        XCTAssertNotNil(try secrets.secret(for: secondID))

        model.unpair()
        XCTAssertFalse(model.configuration.isPaired)
        XCTAssertFalse(model.configuration.isEnabled)
        XCTAssertNil(try secrets.secret(for: secondID))
    }

    private func makeConfiguredService() throws -> (TailOpsCompanionReceiverService, URL, CaptureBox) {
        let root = temporaryRoot()
        let store = SharedSnapshotStore(baseURLs: [root])
        try store.saveCompanionConfiguration(
            TailOpsCompanionConfiguration(
                isEnabled: true,
                port: 39118,
                pairingID: pairingID,
                copyNotificationsEnabled: true
            )
        )
        let recorder = CaptureBox()
        let service = TailOpsCompanionReceiverService(
            store: store,
            secretStore: InMemoryCompanionSecretStore(secrets: [pairingID: secret]),
            clipboardWriter: { recorder.clipboardValues.append($0); return true },
            notifier: { source, isTest in recorder.notifications.append((source, isTest)) }
        )
        return (service, root, recorder)
    }

    private func makeRequest(
        event: TailOpsCompanionEvent,
        secretOverride: String? = nil
    ) throws -> Data {
        let envelope = try TailOpsCompanionCrypto.seal(
            event: event,
            pairingID: pairingID,
            secret: secretOverride ?? secret
        )
        let body = try TailOpsCompanionCrypto.companionJSONEncoder().encode(envelope)
        let header = "POST /companion/v1/event HTTP/1.1\r\nHost: 100.64.0.1:39118\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(header.utf8) + body
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(
            path: "TailOpsCompanionTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
    }
}

private final class CaptureBox: @unchecked Sendable {
    var clipboardValues: [String] = []
    var notifications: [(String, Bool)] = []
}

private final class TestToggle: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled: Bool

    init(succeed: Bool) { self.enabled = succeed }

    var isEnabled: Bool {
        get { lock.withLock { enabled } }
        set { lock.withLock { enabled = newValue } }
    }
}

private final class InMemoryCompanionSecretStore: TailOpsCompanionSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: String]

    init(secrets: [String: String]) {
        self.secrets = secrets
    }

    func secret(for pairingID: String) throws -> String? {
        lock.withLock { secrets[pairingID] }
    }

    func save(secret: String, for pairingID: String) throws {
        lock.withLock { secrets[pairingID] = secret }
    }

    func deleteSecret(for pairingID: String) throws {
        lock.withLock { _ = secrets.removeValue(forKey: pairingID) }
    }
}

private final class ThrowingReplayCompanionStore: TailOpsCompanionStateStoring, @unchecked Sendable {
    struct SimulatedFailure: Error {}
    let configuration: TailOpsCompanionConfiguration

    init(configuration: TailOpsCompanionConfiguration) {
        self.configuration = configuration
    }

    func loadCompanionConfiguration() throws -> TailOpsCompanionConfiguration? { configuration }
    func saveCompanionConfiguration(_ configuration: TailOpsCompanionConfiguration) throws {}
    func loadCompanionLastEvent() throws -> TailOpsCompanionLastEvent? { nil }
    func saveCompanionLastEvent(_ event: TailOpsCompanionLastEvent?) throws {}
    func loadCompanionReplayRecords(at date: Date) throws -> [TailOpsCompanionReplayRecord] { [] }
    func saveCompanionReplayRecords(_ records: [TailOpsCompanionReplayRecord], at date: Date) throws {
        throw SimulatedFailure()
    }
}
