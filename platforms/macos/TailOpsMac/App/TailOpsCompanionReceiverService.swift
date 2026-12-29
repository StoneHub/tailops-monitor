import AppKit
import CoreImage
import CryptoKit
import Foundation
@preconcurrency import Network
import TailOpsCore
import TailOpsShared
@preconcurrency import UserNotifications

extension Notification.Name {
    static let tailOpsCompanionStatusDidChange = Notification.Name("dev.tailops.monitor.companion-status-did-change")
    static let tailOpsOpenCompanionSettings = Notification.Name("dev.tailops.monitor.open-companion-settings")
}

struct TailOpsCompanionListenerStatus: Equatable, Sendable {
    let isListening: Bool
    let boundAddresses: [String]
    let port: Int
    let lastError: String?

    static func stopped(port: Int = TailOpsCompanionConfiguration.defaultPort, lastError: String? = nil) -> Self {
        Self(isListening: false, boundAddresses: [], port: port, lastError: lastError)
    }
}

enum TailOpsCompanionReceiverError: Error, Equatable, Sendable {
    case invalidRequest
    case tooLarge
    case disabled
    case unauthorized
    case invalidPayload
    case invalidTime
    case replay
    case clipboardUnavailable

    var httpStatus: String {
        switch self {
        case .invalidRequest:
            return "400 Bad Request"
        case .tooLarge:
            return "413 Payload Too Large"
        case .disabled:
            return "503 Service Unavailable"
        case .unauthorized:
            return "401 Unauthorized"
        case .invalidPayload:
            return "422 Unprocessable Entity"
        case .invalidTime:
            return "400 Bad Request"
        case .replay:
            return "409 Conflict"
        case .clipboardUnavailable:
            return "500 Internal Server Error"
        }
    }
}

final class TailOpsCompanionReceiverService: @unchecked Sendable {
    static let shared = TailOpsCompanionReceiverService()

    static let maximumHeaderBytes = 8 * 1024
    static let maximumBodyBytes = 8 * 1024
    static let maximumRequestBytes = maximumHeaderBytes + maximumBodyBytes + 4
    static let maximumConnections = 8
    static let requestTimeout: TimeInterval = 10
    static let addressRetryInterval: TimeInterval = 30
    static let maxClockSkewSeconds: TimeInterval = 60
    static let maxEventLifetimeSeconds: TimeInterval = 180
    static let maxSourceBytes = 128

    typealias ClipboardWriter = @Sendable (String) -> Bool
    typealias CodeFreeNotifier = @Sendable (_ source: String, _ isTest: Bool) -> Void

    private let queue = DispatchQueue(label: "dev.tailops.monitor.companion-receiver")
    private var listeners: [NWListener] = []
    private var boundHosts: [NWEndpoint.Host] = []
    private var boundPort: NWEndpoint.Port?
    private var pathMonitor: NWPathMonitor?
    private var pendingRetry: DispatchWorkItem?
    private var retryDelay: TimeInterval = 30
    private var activeConnections = Set<ObjectIdentifier>()
    private var deadlines: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var latestStatus = TailOpsCompanionListenerStatus.stopped()
    private let statusLock = NSLock()

    private let store: any TailOpsCompanionStateStoring
    private let secretStore: any TailOpsCompanionSecretStoring
    private let clipboardWriter: ClipboardWriter
    private let notifier: CodeFreeNotifier

    init(
        store: any TailOpsCompanionStateStoring = SharedSnapshotStore(),
        secretStore: any TailOpsCompanionSecretStoring = TailOpsCompanionSecretStore(),
        clipboardWriter: @escaping ClipboardWriter = TailOpsCompanionReceiverService.defaultClipboardWriter,
        notifier: @escaping CodeFreeNotifier = TailOpsCompanionReceiverService.defaultNotifier
    ) {
        self.store = store
        self.secretStore = secretStore
        self.clipboardWriter = clipboardWriter
        self.notifier = notifier
    }

    func start() {
        queue.async { [self] in refreshListeners() }
    }

    func reload() {
        queue.async { [self] in refreshListeners() }
    }

    func stop() {
        queue.async { [self] in
            stopListeners()
            updateStatus(.stopped())
        }
    }

    func currentStatus() -> TailOpsCompanionListenerStatus {
        statusLock.withLock { latestStatus }
    }

    private func updateStatus(_ status: TailOpsCompanionListenerStatus) {
        let changed = statusLock.withLock { () -> Bool in
            if latestStatus == status { return false }
            latestStatus = status
            return true
        }
        if changed {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .tailOpsCompanionStatusDidChange, object: nil)
            }
        }
    }

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in self?.refreshListeners() }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    private func refreshListeners() {
        let configuration = (try? store.loadCompanionConfiguration()) ?? TailOpsCompanionConfiguration()
        guard configuration.isEnabled, configuration.isPaired else {
            stopListeners()
            updateStatus(.stopped(port: configuration.port))
            return
        }
        guard let port = Self.port(from: configuration.port) else {
            stopListeners()
            updateStatus(.stopped(port: configuration.port, lastError: "Companion receiver port is invalid."))
            return
        }

        startPathMonitor()
        let hosts = TailnetInterface.bindHosts(
            from: TailnetInterface.interfaceAddresses()
        )
        if !listeners.isEmpty, hosts == boundHosts, port == boundPort {
            return
        }

        stopListeners()
        guard !hosts.isEmpty else {
            updateStatus(.stopped(port: configuration.port, lastError: "Waiting for Tailscale address."))
            scheduleRefresh(after: Self.addressRetryInterval)
            return
        }

        var started: [NWListener] = []
        for host in hosts {
            do {
                let parameters = Self.listenerParameters(host: host, port: port)
                let listener = try NWListener(using: parameters)
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self, let listener else { return }
                    guard self.listeners.contains(where: { $0 === listener }) else { return }
                    switch state {
                    case .ready:
                        self.retryDelay = 30
                        self.updateStatus(
                            TailOpsCompanionListenerStatus(
                                isListening: true,
                                boundAddresses: self.boundHosts.map(Self.cleanedHostString),
                                port: Int(port.rawValue),
                                lastError: nil
                            )
                        )
                    case .failed(let error):
                        self.updateStatus(
                            .stopped(
                                port: Int(port.rawValue),
                                lastError: "Listener failed: \(error.localizedDescription)"
                            )
                        )
                        self.listenerDidStop(listener)
                    case .waiting:
                        self.listenerDidStop(listener)
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
                listener.start(queue: queue)
                started.append(listener)
            } catch {
                started.forEach { $0.cancel() }
                updateStatus(
                    .stopped(
                        port: Int(port.rawValue),
                        lastError: "Listener failed: \(error.localizedDescription)"
                    )
                )
                scheduleBackoffRetry()
                return
            }
        }
        listeners = started
        boundHosts = hosts
        boundPort = port
    }

    private func stopListeners() {
        pendingRetry?.cancel()
        pendingRetry = nil
        listeners.forEach { $0.cancel() }
        listeners = []
        boundHosts = []
        boundPort = nil
    }

    private func listenerDidStop(_ listener: NWListener) {
        listener.cancel()
        guard listeners.contains(where: { $0 === listener }) else { return }
        stopListeners()
        scheduleBackoffRetry()
    }

    private func scheduleBackoffRetry() {
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 15 * 60)
        scheduleRefresh(after: delay)
    }

    private func scheduleRefresh(after delay: TimeInterval) {
        pendingRetry?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingRetry = nil
            self.refreshListeners()
        }
        pendingRetry = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    static func listenerParameters(host: NWEndpoint.Host, port: NWEndpoint.Port) -> NWParameters {
        let parameters = NWParameters.tcp
        // Required on macOS so IPv4 and IPv6 listeners can bind the same port on the Tailscale utun interface.
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: port)
        return parameters
    }

    static func cleanedHostString(_ host: NWEndpoint.Host) -> String {
        let raw = "\(host)"
        if let percent = raw.firstIndex(of: "%") {
            return String(raw[..<percent])
        }
        return raw
    }

    static func port(from configuredPort: Int) -> NWEndpoint.Port? {
        guard let value = UInt16(exactly: configuredPort), value > 0 else { return nil }
        return NWEndpoint.Port(rawValue: value)
    }

    private func handle(_ connection: NWConnection) {
        guard TailnetInterface.isTailnetAddress(connection.endpoint) else {
            connection.cancel()
            return
        }
        let identifier = ObjectIdentifier(connection)
        connection.start(queue: queue)
        guard activeConnections.count < Self.maximumConnections else {
            sendResponse(status: "429 Too Many Requests", body: nil, on: connection)
            return
        }
        activeConnections.insert(identifier)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            if case .failed = state { self.finish(connection) }
            if case .cancelled = state { self.finish(connection) }
        }
        let deadline = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.sendResponse(status: "408 Request Timeout", body: nil, on: connection)
        }
        deadlines[identifier] = deadline
        queue.asyncAfter(deadline: .now() + Self.requestTimeout, execute: deadline)
        receiveRequest(from: connection, buffer: Data())
    }

    private func receiveRequest(from connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            guard error == nil else { self.finish(connection); return }
            var requestData = buffer
            if let data { requestData.append(data) }

            do {
                let expectedLength = try Self.expectedRequestLength(requestData)
                if let expectedLength {
                    guard requestData.count <= expectedLength else {
                        throw TailOpsCompanionReceiverError.invalidRequest
                    }
                    if requestData.count == expectedLength {
                        let ack = try self.accept(requestData, now: Date())
                        let body = try TailOpsCompanionCrypto.companionJSONEncoder().encode(ack)
                        self.sendResponse(status: "200 OK", body: body, on: connection)
                        return
                    }
                }
                guard !isComplete else { throw TailOpsCompanionReceiverError.invalidRequest }
                self.receiveRequest(from: connection, buffer: requestData)
            } catch let error as TailOpsCompanionReceiverError {
                self.sendResponse(status: error.httpStatus, body: nil, on: connection)
            } catch {
                self.sendResponse(status: "500 Internal Server Error", body: nil, on: connection)
            }
        }
    }

    private func sendResponse(status: String, body: Data?, on connection: NWConnection) {
        let body = body ?? Data()
        let contentType = body.isEmpty ? "" : "Content-Type: application/json\r\n"
        let header = "HTTP/1.1 \(status)\r\n\(contentType)Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { [weak self] _ in
            self?.finish(connection)
        })
    }

    private func finish(_ connection: NWConnection) {
        let identifier = ObjectIdentifier(connection)
        deadlines.removeValue(forKey: identifier)?.cancel()
        activeConnections.remove(identifier)
        connection.cancel()
    }

    func accept(_ data: Data, now: Date = Date()) throws -> TailOpsCompanionAcknowledgement {
        let body = try Self.parseCompleteRequestBody(data)
        let envelope: TailOpsCompanionEnvelope
        do {
            envelope = try TailOpsCompanionCrypto.companionJSONDecoder().decode(
                TailOpsCompanionEnvelope.self,
                from: body
            )
        } catch {
            throw TailOpsCompanionReceiverError.invalidPayload
        }

        guard envelope.version == TailOpsCompanionEnvelope.currentVersion,
              UUID(uuidString: envelope.pairingID) != nil
        else {
            throw TailOpsCompanionReceiverError.invalidPayload
        }

        let configuration = try store.loadCompanionConfiguration() ?? TailOpsCompanionConfiguration()
        guard configuration.isEnabled else {
            throw TailOpsCompanionReceiverError.disabled
        }
        guard let activePairingID = configuration.pairingID,
              activePairingID == envelope.pairingID,
              let secret = try secretStore.secret(for: activePairingID)
        else {
            throw TailOpsCompanionReceiverError.unauthorized
        }

        let event: TailOpsCompanionEvent
        do {
            event = try TailOpsCompanionCrypto.open(envelope: envelope, secret: secret)
        } catch TailOpsCompanionCryptoError.authenticationFailed,
                TailOpsCompanionCryptoError.invalidSecret,
                TailOpsCompanionCryptoError.invalidNonce,
                TailOpsCompanionCryptoError.invalidCiphertext {
            throw TailOpsCompanionReceiverError.unauthorized
        } catch {
            throw TailOpsCompanionReceiverError.invalidPayload
        }

        guard UUID(uuidString: event.messageID) != nil else {
            throw TailOpsCompanionReceiverError.invalidPayload
        }
        guard event.sentAt <= now.addingTimeInterval(Self.maxClockSkewSeconds),
              event.expiresAt > now,
              event.expiresAt > event.sentAt,
              event.expiresAt.timeIntervalSince(event.sentAt) <= Self.maxEventLifetimeSeconds
        else {
            throw TailOpsCompanionReceiverError.invalidTime
        }

        let sourceLabel = Self.sanitizedSource(event.source)
        let isTest = event.isTest ?? false

        var replayRecords = try store.loadCompanionReplayRecords(at: now)
        guard !replayRecords.contains(where: { $0.messageID == event.messageID }) else {
            throw TailOpsCompanionReceiverError.replay
        }

        switch event.kind {
        case .otp:
            guard let code = event.code, TailOpsCompanionOTPValidator.isValidCode(code) else {
                throw TailOpsCompanionReceiverError.invalidPayload
            }
            let previousReplayRecords = replayRecords
            replayRecords.append(.init(messageID: event.messageID, expiresAt: event.expiresAt))
            try store.saveCompanionReplayRecords(replayRecords, at: now)
            guard clipboardWriter(code) else {
                try? store.saveCompanionReplayRecords(previousReplayRecords, at: now)
                throw TailOpsCompanionReceiverError.clipboardUnavailable
            }
            let lastEvent = TailOpsCompanionLastEvent(
                kind: event.kind.rawValue,
                source: sourceLabel,
                isTest: isTest,
                receivedAt: now
            )
            try? store.saveCompanionLastEvent(lastEvent)
            if configuration.copyNotificationsEnabled {
                notifier(sourceLabel, isTest)
            }
        case .ping:
            replayRecords.append(.init(messageID: event.messageID, expiresAt: event.expiresAt))
            try store.saveCompanionReplayRecords(replayRecords, at: now)
            let lastEvent = TailOpsCompanionLastEvent(
                kind: event.kind.rawValue,
                source: sourceLabel,
                isTest: isTest,
                receivedAt: now
            )
            try? store.saveCompanionLastEvent(lastEvent)
        }

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .tailOpsCompanionStatusDidChange, object: nil)
        }

        return TailOpsCompanionAcknowledgement(
            accepted: true,
            messageID: event.messageID,
            kind: event.kind.rawValue,
            receivedAt: now
        )
    }

    private static func sanitizedSource(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return "Android" }
        var result = ""
        for scalar in trimmed.unicodeScalars {
            if scalar.properties.isDefaultIgnorableCodePoint || CharacterSet.controlCharacters.contains(scalar) {
                continue
            }
            let next = result + String(scalar)
            if next.utf8.count > maxSourceBytes { break }
            result = next
        }
        return result.isEmpty ? "Android" : result
    }

    static func expectedRequestLength(_ data: Data) throws -> Int? {
        guard data.count <= maximumRequestBytes else { throw TailOpsCompanionReceiverError.tooLarge }
        let separator = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: separator) else {
            guard data.count <= maximumHeaderBytes else { throw TailOpsCompanionReceiverError.tooLarge }
            return nil
        }
        guard range.lowerBound <= maximumHeaderBytes else { throw TailOpsCompanionReceiverError.tooLarge }
        let contentLength = try parseHeader(Data(data[..<range.lowerBound]))
        return range.upperBound + contentLength
    }

    private static func parseCompleteRequestBody(_ data: Data) throws -> Data {
        guard let expected = try expectedRequestLength(data), expected == data.count,
              let range = data.range(of: Data("\r\n\r\n".utf8))
        else {
            throw TailOpsCompanionReceiverError.invalidRequest
        }
        return Data(data[range.upperBound...])
    }

    private static func parseHeader(_ data: Data) throws -> Int {
        guard let text = String(data: data, encoding: .utf8) else {
            throw TailOpsCompanionReceiverError.invalidRequest
        }
        let lines = text.components(separatedBy: "\r\n")
        guard lines.first == "POST /companion/v1/event HTTP/1.1" else {
            throw TailOpsCompanionReceiverError.invalidRequest
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { throw TailOpsCompanionReceiverError.invalidRequest }
            let name = parts[0].lowercased()
            guard !name.isEmpty, headers[name] == nil else {
                throw TailOpsCompanionReceiverError.invalidRequest
            }
            headers[name] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        let contentType = headers["content-type"]?.lowercased() ?? ""
        let isJSON = contentType == "application/json" || contentType.hasPrefix("application/json;")
        guard isJSON,
              headers["transfer-encoding"] == nil,
              let lengthText = headers["content-length"],
              !lengthText.isEmpty,
              lengthText.allSatisfy(\.isNumber),
              let length = Int(lengthText),
              (1...maximumBodyBytes).contains(length)
        else {
            throw TailOpsCompanionReceiverError.invalidRequest
        }
        return length
    }

    static let transientPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let concealedPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    @MainActor
    static func writeConcealedClipboard(_ value: String) -> Bool {
        let item = NSPasteboardItem()
        item.setString(value, forType: .string)
        item.setData(Data(), forType: transientPasteboardType)
        item.setData(Data(), forType: concealedPasteboardType)
        let pasteboard = NSPasteboard.general
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        return pasteboard.writeObjects([item])
    }

    static let defaultClipboardWriter: ClipboardWriter = { code in
        if Thread.isMainThread {
            return MainActor.assumeIsolated { writeConcealedClipboard(code) }
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated { writeConcealedClipboard(code) }
        }
    }

    static func notificationText(source: String, isTest: Bool) -> (title: String, body: String) {
        (isTest ? "Test code ready to paste" : "Code ready to paste", "From \(source). Press ⌘V.")
    }

    /// True when macOS has notifications turned off for TailOps, so a copied code would arrive silently.
    static let defaultNotificationsBlocked: @Sendable () async -> Bool = {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return false }
        return await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    static let defaultNotifier: CodeFreeNotifier = { source, isTest in
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let post: @Sendable () -> Void = {
            let content = UNMutableNotificationContent()
            let text = notificationText(source: source, isTest: isTest)
            content.title = text.title
            content.body = text.body
            let request = UNNotificationRequest(
                identifier: "tailops-companion-\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request)
        }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                post()
            case .notDetermined:
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in
                    if granted { post() }
                }
            default:
                break
            }
        }
    }
}

@MainActor
final class TailOpsCompanionSettingsModel: ObservableObject {
    @Published var configuration: TailOpsCompanionConfiguration
    @Published var listenerStatus: TailOpsCompanionListenerStatus
    @Published var lastEvent: TailOpsCompanionLastEvent?
    @Published var errorMessage: String?
    @Published var showsPairingQR = false
    @Published var didCopyPairingLink = false
    @Published private(set) var notificationsBlocked = false

    private let store: any TailOpsCompanionStateStoring
    private let secretStore: any TailOpsCompanionSecretStoring
    private let tailnetStore: any TailnetStateStoring
    private let receiver: TailOpsCompanionReceiverService
    private let checkNotificationsBlocked: @Sendable () async -> Bool
    private var observationTask: Task<Void, Never>?

    init(
        store: any TailOpsCompanionStateStoring = SharedSnapshotStore(),
        secretStore: any TailOpsCompanionSecretStoring = TailOpsCompanionSecretStore(),
        tailnetStore: any TailnetStateStoring = SharedSnapshotStore(),
        receiver: TailOpsCompanionReceiverService = .shared,
        checkNotificationsBlocked: @escaping @Sendable () async -> Bool = TailOpsCompanionReceiverService.defaultNotificationsBlocked
    ) {
        self.store = store
        self.secretStore = secretStore
        self.tailnetStore = tailnetStore
        self.receiver = receiver
        self.checkNotificationsBlocked = checkNotificationsBlocked
        self.configuration = (try? store.loadCompanionConfiguration()) ?? TailOpsCompanionConfiguration()
        self.listenerStatus = receiver.currentStatus()
        self.lastEvent = try? store.loadCompanionLastEvent()
        self.observationTask = Task { [weak self] in
            // Xcode 16 refuses to pass a Notification across actors, so drop it first.
            for await _ in NotificationCenter.default.notifications(named: .tailOpsCompanionStatusDidChange).map({ _ in () }) {
                guard let self else { break }
                self.refreshLiveState()
            }
        }
    }

    deinit {
        observationTask?.cancel()
    }

    func refreshLiveState() {
        listenerStatus = receiver.currentStatus()
        lastEvent = try? store.loadCompanionLastEvent()
    }

    func refreshNotificationPermission() async {
        notificationsBlocked = await checkNotificationsBlocked()
    }

    func openNotificationSettings() {
        let pane = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        guard let url = URL(string: "\(pane)?id=\(Bundle.main.bundleIdentifier ?? "dev.tailops.monitor")") else { return }
        NSWorkspace.shared.open(url)
    }

    func setEnabled(_ enabled: Bool) {
        configuration.isEnabled = enabled
        if enabled && !configuration.isPaired {
            ensurePairingKey()
        } else {
            persistAndReload()
        }
    }

    func setCopyNotificationsEnabled(_ enabled: Bool) {
        configuration.copyNotificationsEnabled = enabled
        persistAndReload()
    }

    func generateOrRotatePairing() {
        let oldPairingID = configuration.pairingID
        let newPairingID = UUID().uuidString.lowercased()
        let newSecret = TailOpsCompanionCrypto.generateSecret()
        do {
            try secretStore.save(secret: newSecret, for: newPairingID)
            configuration.pairingID = newPairingID
            configuration.isEnabled = true
            try store.saveCompanionConfiguration(configuration)
            if let oldPairingID, oldPairingID != newPairingID {
                try? secretStore.deleteSecret(for: oldPairingID)
            }
            errorMessage = nil
            showsPairingQR = true
            receiver.reload()
            refreshLiveState()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func unpair() {
        let oldPairingID = configuration.pairingID
        configuration.pairingID = nil
        configuration.isEnabled = false
        showsPairingQR = false
        do {
            try store.saveCompanionConfiguration(configuration)
            if let oldPairingID {
                try? secretStore.deleteSecret(for: oldPairingID)
            }
            errorMessage = nil
            receiver.reload()
            refreshLiveState()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func currentTailnetHost() -> String? {
        let bound = listenerStatus.boundAddresses.first(where: { !$0.contains(":") })
            ?? listenerStatus.boundAddresses.first
        if let bound { return bound }
        let live = TailnetInterface.bindHosts(
            from: TailnetInterface.interfaceAddresses()
        ).map(TailOpsCompanionReceiverService.cleanedHostString)
        if let ipv4 = live.first(where: { !$0.contains(":") }) { return ipv4 }
        if let any = live.first { return any }
        if let snapshot = try? tailnetStore.load(),
           let thisDevice = snapshot.hosts.first(where: { $0.role == .thisDevice })
        {
            return thisDevice.primaryAddress ?? thisDevice.magicDNSName
        }
        return nil
    }

    func currentHostDisplayName() -> String {
        if let snapshot = try? tailnetStore.load(),
           let name = snapshot.hosts.first(where: { $0.role == .thisDevice })?.name,
           !name.isEmpty
        {
            return name
        }
        return Host.current().localizedName ?? "Mac"
    }

    func pairingURLString() -> String? {
        guard let pairingID = configuration.pairingID,
              let secret = try? secretStore.secret(for: pairingID),
              let host = currentTailnetHost()
        else {
            return nil
        }
        let payload = TailOpsCompanionPairingPayload(
            pairingID: pairingID,
            host: host,
            port: configuration.port,
            name: currentHostDisplayName(),
            secret: secret
        )
        return payload.makeURL()?.absoluteString
    }

    func pairingQRImage() -> NSImage? {
        guard let text = pairingURLString(),
              let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator")
        else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }

    func copyPairingLink() {
        guard let link = pairingURLString() else {
            errorMessage = "Tailscale address unavailable for pairing link."
            return
        }
        guard TailOpsCompanionReceiverService.writeConcealedClipboard(link) else {
            errorMessage = "Could not copy pairing link to clipboard."
            return
        }
        didCopyPairingLink = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            didCopyPairingLink = false
        }
    }

    private func ensurePairingKey() {
        if configuration.isPaired,
           let id = configuration.pairingID,
           (try? secretStore.secret(for: id)) != nil
        {
            persistAndReload()
            return
        }
        generateOrRotatePairing()
    }

    private func persistAndReload() {
        do {
            try store.saveCompanionConfiguration(configuration)
            errorMessage = nil
            receiver.reload()
            refreshLiveState()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
