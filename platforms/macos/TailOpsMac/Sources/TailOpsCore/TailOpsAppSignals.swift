import Foundation

public struct TailOpsRefreshRequest: Codable, Equatable, Sendable {
    public let requestedAt: Date

    public init(requestedAt: Date = Date()) {
        self.requestedAt = requestedAt
    }
}

public struct TailOpsRefreshHealth: Codable, Equatable, Sendable {
    public let lastAttemptAt: Date?
    public let lastSuccessAt: Date?
    public let lastError: String?

    public init(lastAttemptAt: Date? = nil, lastSuccessAt: Date? = nil, lastError: String? = nil) {
        self.lastAttemptAt = lastAttemptAt
        self.lastSuccessAt = lastSuccessAt
        self.lastError = lastError
    }

    public var hasFailedSinceLastSuccess: Bool {
        guard lastError != nil, let lastAttemptAt else { return false }
        guard let lastSuccessAt else { return true }
        return lastAttemptAt > lastSuccessAt
    }

    public var isRefreshInProgress: Bool {
        guard lastError == nil, let lastAttemptAt else { return false }
        guard let lastSuccessAt else { return true }
        return lastAttemptAt > lastSuccessAt
    }

    public func isRefreshInProgress(at date: Date, timeout: TimeInterval = 120) -> Bool {
        guard isRefreshInProgress, let lastAttemptAt else { return false }
        return date.timeIntervalSince(lastAttemptAt) < timeout
    }

    public func hasTimedOut(at date: Date, timeout: TimeInterval = 120) -> Bool {
        guard isRefreshInProgress, let lastAttemptAt else { return false }
        return date.timeIntervalSince(lastAttemptAt) >= timeout
    }

    /// A widget tap is pending before the host has started its attempt. Derive
    /// that state when reading, rather than letting the intent overwrite health
    /// that the host may be updating at the same time.
    public func including(_ request: TailOpsRefreshRequest?) -> TailOpsRefreshHealth {
        guard let request,
              lastAttemptAt.map({ request.requestedAt > $0 }) ?? true,
              lastSuccessAt.map({ request.requestedAt > $0 }) ?? true
        else { return self }
        return TailOpsRefreshHealth(lastAttemptAt: request.requestedAt, lastSuccessAt: lastSuccessAt)
    }
}

public enum TailOpsRefreshSignal {
    public static let notificationName = "dev.tailops.monitor.refresh"
    public static let url = URL(string: "tailops://refresh")!
}

public enum TailOpsSettingsOpenSignal {
    public static let url = URL(string: "tailops://settings")!
}

public enum TailOpsHostDetailsSignal {
    public static let host = "host"

    public static func url(forHostID hostID: String) -> URL {
        var components = URLComponents()
        components.scheme = TailOpsSettingsOpenSignal.url.scheme
        components.host = host
        components.queryItems = [URLQueryItem(name: "id", value: hostID)]
        return components.url ?? URL(string: "tailops://host")!
    }

    public static func hostID(from url: URL) -> String? {
        guard url.scheme == TailOpsSettingsOpenSignal.url.scheme,
              url.host == host,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let value = components.queryItems?.first(where: { $0.name == "id" })?.value
        else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

public enum TailOpsWormholeSignal {
    public static let notificationName = "dev.tailops.monitor.openWormhole"
    public static let url = URL(string: "tailops://wormhole")!
}

public struct TailOpsWormholeOpenRequest: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Equatable, Sendable {
        case send
        case receive
    }

    public let mode: Mode
    public let contactID: String?
    public let pendingTransferID: String?
    public let requestedAt: Date

    public init(mode: Mode, contactID: String? = nil, pendingTransferID: String? = nil, requestedAt: Date = Date()) {
        self.mode = mode
        self.contactID = contactID
        self.pendingTransferID = pendingTransferID
        self.requestedAt = requestedAt
    }

    /// Requests are written by a widget tap and consumed at launch or activation;
    /// an old file left behind must not reopen the window later.
    public func isFresh(at date: Date = Date(), maximumAge: TimeInterval = 120) -> Bool {
        date.timeIntervalSince(requestedAt) <= maximumAge
    }
}
