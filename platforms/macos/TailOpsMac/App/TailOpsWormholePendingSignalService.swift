@preconcurrency import Network
import CryptoKit
import Foundation
import TailOpsCore
import TailOpsShared

struct TailOpsWormholePendingSignalPayload: Codable, Equatable, Sendable {
    let version: Int
    let messageID: String
    let pairingID: String
    let senderName: String
    let fileName: String
    let fileSizeBytes: Int64?
    let createdAt: Date
    let expiresAt: Date

    init(transfer: TailOpsWormholePendingTransfer) {
        version = 1
        messageID = transfer.id
        pairingID = transfer.pairingID
        senderName = transfer.senderName
        fileName = transfer.fileName
        fileSizeBytes = transfer.fileSizeBytes
        createdAt = transfer.createdAt
        expiresAt = transfer.expiresAt
    }
}

struct TailOpsWormholePendingSignalAcknowledgement: Codable, Equatable, Sendable {
    let messageID: String
    let acceptedAt: Date
}

final class TailOpsWormholePendingSignalServer: @unchecked Sendable {
    static let shared = TailOpsWormholePendingSignalServer()
    static let maximumHeaderBytes = 8 * 1024
    static let maximumBodyBytes = 16 * 1024
    static let maximumRequestBytes = maximumHeaderBytes + maximumBodyBytes + 4
    static let maximumConnections = 8
    static let requestTimeout: TimeInterval = 10
    static let defaultPort = 39117

    /// How often to look again for the Mac's own tailnet address while Tailscale
    /// is not up. Interface changes also trigger a look straight away.
    static let addressRetryInterval: TimeInterval = 30

    private let queue = DispatchQueue(label: "dev.tailops.monitor.wormhole-pending")
    private var listeners: [NWListener] = []
    private var boundHosts: [NWEndpoint.Host] = []
    private var boundPort: NWEndpoint.Port?
    private var pathMonitor: NWPathMonitor?
    private var pendingRetry: DispatchWorkItem?
    private var retryDelay: TimeInterval = 30
    private var activeConnections = Set<ObjectIdentifier>()
    private var deadlines: [ObjectIdentifier: DispatchWorkItem] = [:]
    private let wormholeStore: any TailOpsWormholeStateStoring
    private let secretStore: any TailOpsWormholeSecretStoring

    init(
        wormholeStore: any TailOpsWormholeStateStoring = SharedSnapshotStore(),
        secretStore: any TailOpsWormholeSecretStoring = TailOpsWormholeSecretStore()
    ) {
        self.wormholeStore = wormholeStore
        self.secretStore = secretStore
    }

    /// Starts listening once at least one Wormhole contact is paired. Safe to call
    /// repeatedly. The listener binds only to this Mac's own tailnet addresses, never
    /// to every interface, so devices on the local Wi-Fi cannot reach the port. While
    /// Tailscale is down it waits and binds when the address appears, and it rebinds
    /// when the address changes.
    func start() {
        queue.async { [self] in refreshListeners() }
    }

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in self?.refreshListeners() }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    /// Runs on `queue`. Brings the listeners in line with the paired contacts, the
    /// configured port and the tailnet addresses this Mac has right now.
    private func refreshListeners() {
        let configuration = (try? wormholeStore.loadWormholeConfiguration()) ?? TailOpsWormholeConfiguration()
        guard !configuration.contacts.isEmpty else {
            stopListeners()
            return
        }
        guard let port = Self.port(from: configuration.pendingSignalPort) else {
            stopListeners()
            Self.publishServiceError("The Wormhole signal port is invalid.")
            return
        }
        startPathMonitor()
        let hosts = Self.tailnetBindHosts(from: Self.interfaceAddresses())
        if !listeners.isEmpty, hosts == boundHosts, port == boundPort { return }
        stopListeners()
        guard !hosts.isEmpty else {
            // Tailscale is not up yet. Never fall back to every interface; look again later.
            scheduleRefresh(after: Self.addressRetryInterval)
            return
        }

        var started: [NWListener] = []
        for host in hosts {
            do {
                let parameters = NWParameters.tcp
                parameters.allowLocalEndpointReuse = true
                parameters.requiredLocalEndpoint = .hostPort(host: host, port: port)
                let listener = try NWListener(using: parameters)
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self, let listener else { return }
                    switch state {
                    case .ready:
                        self.retryDelay = 30
                    case .failed(let error):
                        Self.publishServiceError("Wormhole signal listener failed: \(error.localizedDescription)")
                        self.listenerDidStop(listener)
                    case .waiting:
                        // The tailnet address went away under the listener; rebind once it is back.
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
                Self.publishServiceError("Wormhole signal listener failed: \(error.localizedDescription)")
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

    /// A port held by another process (for example a second build) frees up later.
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

    static func port(from configuredPort: Int?) -> NWEndpoint.Port? {
        guard let value = UInt16(exactly: configuredPort ?? defaultPort), value > 0 else { return nil }
        return NWEndpoint.Port(rawValue: value)
    }

    /// The addresses to bind: this Mac's own tailnet addresses, without duplicates,
    /// in a stable order so a rescan that finds the same addresses changes nothing.
    static func tailnetBindHosts(from candidates: [NWEndpoint.Host]) -> [NWEndpoint.Host] {
        var seen = Set<String>()
        return candidates
            .filter { isTailnetHost($0, allowIPv4Mapped: false) }
            .filter { seen.insert("\($0)").inserted }
            .sorted { "\($0)" < "\($1)" }
    }

    /// Every address on an interface that is up, as reported by `getifaddrs`.
    static func interfaceAddresses() -> [NWEndpoint.Host] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var hosts: [NWEndpoint.Host] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard entry.pointee.ifa_flags & UInt32(IFF_UP) != 0, let address = entry.pointee.ifa_addr else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                let raw = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                let bytes = withUnsafeBytes(of: raw, { Data($0) })
                if let ipv4 = IPv4Address(bytes) { hosts.append(.ipv4(ipv4)) }
            case AF_INET6:
                let raw = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                let bytes = withUnsafeBytes(of: raw, { Data($0) })
                if let ipv6 = IPv6Address(bytes) { hosts.append(.ipv6(ipv6)) }
            default:
                continue
            }
        }
        return hosts
    }

    /// Pending notices only travel over the tailnet, so connections from any other
    /// network are dropped before they can occupy a connection slot.
    static func isTailnetAddress(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        return isTailnetHost(host, allowIPv4Mapped: true)
    }

    private static func isTailnetHost(_ host: NWEndpoint.Host, allowIPv4Mapped: Bool) -> Bool {
        switch host {
        case .ipv4(let address):
            return isTailnetIPv4([UInt8](address.rawValue))
        case .ipv6(let address):
            let bytes = [UInt8](address.rawValue)
            guard bytes.count == 16 else { return false }
            let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
            if isIPv4Mapped { return allowIPv4Mapped && isTailnetIPv4(Array(bytes[12..<16])) }
            return Array(bytes[0..<6]) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
        default:
            return false
        }
    }

    private static func isTailnetIPv4(_ bytes: [UInt8]) -> Bool {
        bytes.count == 4 && bytes[0] == 100 && bytes[1] & 0xc0 == 64
    }

    private func handle(_ connection: NWConnection) {
        guard Self.isTailnetAddress(connection.endpoint) else {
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
                        throw TailOpsWormholePendingSignalError.invalidRequest
                    }
                    if requestData.count == expectedLength {
                        let acknowledgement = try self.accept(requestData, now: Date())
                        // A notice lasts minutes; show it now rather than at the next refresh.
                        DispatchQueue.main.async { TailOpsWidgetKind.reloadTimelines() }
                        let body = try Self.encoder.encode(acknowledgement)
                        self.sendResponse(status: "201 Created", body: body, on: connection)
                        return
                    }
                }
                guard !isComplete else { throw TailOpsWormholePendingSignalError.invalidRequest }
                self.receiveRequest(from: connection, buffer: requestData)
            } catch let error as TailOpsWormholePendingSignalError {
                self.sendResponse(status: error.httpStatus, body: nil, on: connection)
            } catch {
                Self.publishServiceError("Wormhole signal could not be stored: \(error.localizedDescription)")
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

    func accept(_ data: Data, now: Date) throws -> TailOpsWormholePendingSignalAcknowledgement {
        let request = try Self.parseCompleteRequest(data)
        let payload = try Self.decoder.decode(TailOpsWormholePendingSignalPayload.self, from: request.body)
        guard payload.version == 1,
              UUID(uuidString: payload.messageID) != nil,
              !payload.pairingID.isEmpty,
              !payload.senderName.isEmpty,
              !payload.fileName.isEmpty,
              payload.senderName.utf8.count <= 256,
              payload.fileName.utf8.count <= 1_024,
              payload.fileSizeBytes.map({ $0 >= 0 }) ?? true
        else { throw TailOpsWormholePendingSignalError.invalidPayload }

        let configuration = try wormholeStore.loadWormholeConfiguration() ?? TailOpsWormholeConfiguration()
        guard let contact = configuration.contacts.first(where: { $0.pairingID == payload.pairingID }),
              let secret = try secretStore.secret(for: contact.id),
              Self.isValidSignature(request.signature, body: request.body, secret: secret)
        else { throw TailOpsWormholePendingSignalError.invalidSignature }

        guard payload.createdAt <= now.addingTimeInterval(120),
              payload.expiresAt > now,
              payload.expiresAt > payload.createdAt,
              payload.expiresAt.timeIntervalSince(payload.createdAt) <= 20 * 60
        else { throw TailOpsWormholePendingSignalError.invalidTime }

        var replayRecords = try wormholeStore.loadWormholeSignalReplayRecords(at: now)
        guard !replayRecords.contains(where: { $0.messageID == payload.messageID }) else {
            throw TailOpsWormholePendingSignalError.replay
        }

        let incoming = TailOpsWormholePendingTransfer(
            id: payload.messageID,
            contactID: contact.id,
            pairingID: payload.pairingID,
            senderName: payload.senderName,
            fileName: payload.fileName,
            fileSizeBytes: payload.fileSizeBytes,
            direction: .incoming,
            createdAt: payload.createdAt,
            expiresAt: payload.expiresAt
        )
        var transfers = try wormholeStore.loadWormholePendingTransfers()
        guard !transfers.contains(where: { $0.id == incoming.id }) else {
            throw TailOpsWormholePendingSignalError.replay
        }
        transfers.append(incoming)
        try wormholeStore.saveWormholePendingTransfers(transfers)
        replayRecords.append(.init(messageID: payload.messageID, expiresAt: payload.expiresAt))
        try wormholeStore.saveWormholeSignalReplayRecords(replayRecords, at: now)
        return .init(messageID: payload.messageID, acceptedAt: now)
    }

    private struct ParsedRequest { let body: Data; let signature: String }

    static func expectedRequestLength(_ data: Data) throws -> Int? {
        guard data.count <= maximumRequestBytes else { throw TailOpsWormholePendingSignalError.tooLarge }
        let separator = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: separator) else {
            guard data.count <= maximumHeaderBytes else { throw TailOpsWormholePendingSignalError.tooLarge }
            return nil
        }
        guard range.lowerBound <= maximumHeaderBytes else { throw TailOpsWormholePendingSignalError.tooLarge }
        let (_, contentLength) = try parseHeader(Data(data[..<range.lowerBound]))
        return range.upperBound + contentLength
    }

    private static func parseCompleteRequest(_ data: Data) throws -> ParsedRequest {
        guard let expected = try expectedRequestLength(data), expected == data.count,
              let range = data.range(of: Data("\r\n\r\n".utf8))
        else { throw TailOpsWormholePendingSignalError.invalidRequest }
        let (headers, _) = try parseHeader(Data(data[..<range.lowerBound]))
        return ParsedRequest(body: Data(data[range.upperBound...]), signature: headers["x-tailops-signature"]!)
    }

    private static func parseHeader(_ data: Data) throws -> ([String: String], Int) {
        guard let text = String(data: data, encoding: .utf8) else { throw TailOpsWormholePendingSignalError.invalidRequest }
        let lines = text.components(separatedBy: "\r\n")
        guard lines.first == "POST /wormhole/pending HTTP/1.1" else { throw TailOpsWormholePendingSignalError.invalidRequest }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { throw TailOpsWormholePendingSignalError.invalidRequest }
            let name = parts[0].lowercased()
            guard !name.isEmpty, headers[name] == nil else { throw TailOpsWormholePendingSignalError.invalidRequest }
            headers[name] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        guard headers["content-type"]?.lowercased() == "application/json",
              headers["transfer-encoding"] == nil,
              let lengthText = headers["content-length"],
              !lengthText.isEmpty,
              lengthText.allSatisfy(\.isNumber),
              let length = Int(lengthText),
              (1...maximumBodyBytes).contains(length),
              let signature = headers["x-tailops-signature"],
              signature.count == 64
        else { throw TailOpsWormholePendingSignalError.invalidRequest }
        return (headers, length)
    }

    static func signature(for body: Data, secret: String) -> String {
        let digest = HMAC<SHA256>.authenticationCode(for: signedData(body), using: SymmetricKey(data: Data(secret.utf8)))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func isValidSignature(_ value: String, body: Data, secret: String) -> Bool {
        guard let authenticationCode = Data(hexString: value), authenticationCode.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            authenticationCode,
            authenticating: signedData(body),
            using: SymmetricKey(data: Data(secret.utf8))
        )
    }

    private static func signedData(_ body: Data) -> Data { Data("tailops-pending-v1\0".utf8) + body }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]; return encoder
    }
    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder
    }

    private static func publishServiceError(_ message: String) {
        NotificationCenter.default.post(name: .tailOpsWormholeSignalServiceFailed, object: message)
    }
}

@MainActor
struct TailOpsWormholePendingSignalClient {
    let tailnetStore: any TailnetStateStoring
    let wormholeStore: any TailOpsWormholeStateStoring
    let secretStore: any TailOpsWormholeSecretStoring

    init(
        tailnetStore: any TailnetStateStoring = SharedSnapshotStore(),
        wormholeStore: any TailOpsWormholeStateStoring = SharedSnapshotStore(),
        secretStore: any TailOpsWormholeSecretStoring = TailOpsWormholeSecretStore()
    ) {
        self.tailnetStore = tailnetStore
        self.wormholeStore = wormholeStore
        self.secretStore = secretStore
    }

    func publish(_ transfer: TailOpsWormholePendingTransfer, to contact: TailOpsWormholeContact) async throws -> TailOpsWormholePendingSignalAcknowledgement {
        guard let nodeID = contact.tailnetNodeID, !nodeID.isEmpty else { throw TailOpsWormholePendingSignalError.noStableRoute }
        guard let snapshot = try tailnetStore.load(),
              let host = snapshot.hosts.first(where: { $0.id == nodeID }),
              let address = host.primaryAddress ?? host.magicDNSName
        else { throw TailOpsWormholePendingSignalError.noStableRoute }
        guard let secret = try secretStore.secret(for: contact.id) else { throw TailOpsWormholePendingSignalError.missingSecret }
        let body = try TailOpsWormholePendingSignalServer.encoder.encode(TailOpsWormholePendingSignalPayload(transfer: transfer))
        let configuration = try wormholeStore.loadWormholeConfiguration() ?? TailOpsWormholeConfiguration()
        guard let port = TailOpsWormholePendingSignalServer.port(from: configuration.pendingSignalPort) else {
            throw TailOpsWormholePendingSignalError.connectionFailed
        }
        let response = try await Self.sendRawPendingRequest(
            body: body,
            signature: TailOpsWormholePendingSignalServer.signature(for: body, secret: secret),
            address: address,
            port: Int(port.rawValue)
        )
        guard response.status == 201,
              let acknowledgement = try? TailOpsWormholePendingSignalServer.decoderForClient.decode(TailOpsWormholePendingSignalAcknowledgement.self, from: response.body),
              acknowledgement.messageID == transfer.id
        else { throw TailOpsWormholePendingSignalError.invalidAcknowledgement }
        return acknowledgement
    }

    private struct RawResponse: Sendable { let status: Int; let body: Data }

    private static func sendRawPendingRequest(body: Data, signature: String, address: String, port: Int) async throws -> RawResponse {
        try await Task.detached(priority: .utility) {
            var readRef: Unmanaged<CFReadStream>?; var writeRef: Unmanaged<CFWriteStream>?
            CFStreamCreatePairWithSocketToHost(nil, address as CFString, UInt32(port), &readRef, &writeRef)
            guard let input = readRef?.takeRetainedValue() as InputStream?,
                  let output = writeRef?.takeRetainedValue() as OutputStream?
            else { throw TailOpsWormholePendingSignalError.connectionFailed }
            input.open(); output.open(); defer { input.close(); output.close() }
            let header = "POST /wormhole/pending HTTP/1.1\r\nHost: \(address):\(port)\r\nContent-Type: application/json\r\nX-TailOps-Signature: \(signature)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            let request = [UInt8](Data(header.utf8) + body)
            let deadline = Date().addingTimeInterval(10)
            var offset = 0
            while offset < request.count, Date() < deadline {
                let count = request.withUnsafeBufferPointer { output.write($0.baseAddress!.advanced(by: offset), maxLength: request.count - offset) }
                if count < 0 { throw TailOpsWormholePendingSignalError.connectionFailed }
                if count == 0 {
                    try await Task.sleep(for: .milliseconds(10))
                } else {
                    offset += count
                }
            }
            guard offset == request.count else { throw TailOpsWormholePendingSignalError.timeout }
            var response = Data(); var buffer = [UInt8](repeating: 0, count: 2_048)
            while Date() < deadline, response.count <= 6 * 1_024 {
                if input.hasBytesAvailable {
                    let count = input.read(&buffer, maxLength: buffer.count)
                    if count < 0 { throw TailOpsWormholePendingSignalError.connectionFailed }
                    if count == 0 { break }
                    response.append(contentsOf: buffer.prefix(count))
                    if Self.responseIsComplete(response) { break }
                } else if input.streamStatus == .atEnd { break }
                else { try await Task.sleep(for: .milliseconds(10)) }
            }
            guard response.count <= 6 * 1_024 else { throw TailOpsWormholePendingSignalError.invalidAcknowledgement }
            return try Self.parseResponse(response)
        }.value
    }

    nonisolated static func responseIsComplete(_ data: Data) -> Bool {
        guard let range = data.range(of: Data("\r\n\r\n".utf8)), range.lowerBound <= 4 * 1_024,
              let header = String(data: data[..<range.lowerBound], encoding: .utf8),
              let lengthLine = header.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("content-length:") }),
              let lengthText = lengthLine.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().first,
              let length = Int(lengthText.trimmingCharacters(in: .whitespaces)),
              (0...2 * 1_024).contains(length)
        else { return false }
        return data.count == range.upperBound + length
    }

    nonisolated static func parseResponseStatus(_ data: Data) throws -> Int {
        try parseResponse(data).status
    }

    private nonisolated static func parseResponse(_ data: Data) throws -> RawResponse {
        guard responseIsComplete(data), let range = data.range(of: Data("\r\n\r\n".utf8)),
              let header = String(data: data[..<range.lowerBound], encoding: .utf8),
              let statusText = header.components(separatedBy: "\r\n").first,
              statusText.hasPrefix("HTTP/1.1 "),
              let statusCode = statusText.split(separator: " ").dropFirst().first,
              let status = Int(statusCode),
              Data(data[range.upperBound...]).count <= 2 * 1_024,
              status != 201 || header.components(separatedBy: "\r\n").contains(where: {
                  $0.lowercased() == "content-type: application/json"
              })
        else { throw TailOpsWormholePendingSignalError.invalidAcknowledgement }
        return RawResponse(status: status, body: Data(data[range.upperBound...]))
    }
}

enum TailOpsWormholePendingSignalError: LocalizedError {
    case invalidRequest, tooLarge, invalidPayload, invalidSignature, invalidTime, replay
    case noStableRoute, missingSecret, connectionFailed, timeout, invalidAcknowledgement

    var httpStatus: String {
        switch self {
        case .tooLarge: "413 Payload Too Large"
        case .replay: "409 Conflict"
        case .invalidSignature, .invalidTime: "403 Forbidden"
        default: "400 Bad Request"
        }
    }
    var errorDescription: String? {
        switch self {
        case .noStableRoute: "Choose a specific Tailnet peer for this Wormhole pairing."
        case .missingSecret: "The Wormhole setup secret is unavailable in Keychain."
        case .connectionFailed: "The paired Mac could not be reached."
        case .timeout: "The paired Mac did not acknowledge the notification in time."
        case .invalidAcknowledgement: "The paired Mac returned an invalid notification acknowledgement."
        case .replay: "This Wormhole notification was already accepted."
        default: "The Wormhole notification was rejected."
        }
    }
}

extension Notification.Name {
    static let tailOpsWormholeSignalServiceFailed = Notification.Name("dev.tailops.monitor.wormhole-signal-failed")
}

private extension Data {
    init?(hexString: String) {
        guard hexString.count.isMultiple(of: 2) else { return nil }
        var result = Data(capacity: hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            result.append(byte); index = next
        }
        self = result
    }
}

private extension TailOpsWormholePendingSignalServer {
    static var decoderForClient: JSONDecoder {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder
    }
}
