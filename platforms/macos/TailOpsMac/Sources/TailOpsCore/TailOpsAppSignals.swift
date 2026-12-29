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

/// One click on a widget's Fix button, saved for the app before the widget opens `tailops://fix`.
/// The link alone does nothing, so a web page that opens it cannot start an agent.
public struct TailOpsFixRequest: Codable, Equatable, Sendable {
    public let hostID: String
    public let requestedAt: Date

    public init(hostID: String, requestedAt: Date = Date()) {
        self.hostID = hostID
        self.requestedAt = requestedAt
    }

    /// A minute covers launching the app; anything older is a click that never arrived.
    public func isFresh(at date: Date = Date()) -> Bool {
        abs(date.timeIntervalSince(requestedAt)) < 60
    }
}

public enum TailOpsFixSignal {
    public static let url = URL(string: "tailops://fix")!
}

/// An agent's or script's wish to have a phone connected, saved before it opens `tailops://phones`.
/// The link alone only shows the page, so a web page that opens it cannot make TailOps write a file.
public struct TailOpsPhonesRequest: Codable, Equatable, Sendable {
    /// Where the app reports `pending`, then `ready`, `failed`, or `cancelled`.
    public let resultPath: String
    /// The caller's `ADB_SERVER_SOCKET`. An app that uses another ADB server cannot help it.
    public let adbServer: String?
    public let requestedAt: Date

    public init(resultPath: String, adbServer: String?, requestedAt: Date = Date()) {
        self.resultPath = resultPath
        self.adbServer = adbServer
        self.requestedAt = requestedAt
    }

    public func isFresh(at date: Date = Date()) -> Bool {
        abs(date.timeIntervalSince(requestedAt)) < 60
    }
}

public enum TailOpsPhonesSignal {
    public static let url = URL(string: "tailops://phones")!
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
