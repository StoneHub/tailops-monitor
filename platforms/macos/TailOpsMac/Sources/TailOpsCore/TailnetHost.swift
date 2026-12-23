import Foundation

public struct TailnetHost: Codable, Equatable, Identifiable, Sendable {
    public enum Role: String, Codable, Equatable, Sendable {
        case thisDevice
        case peer
    }

    public enum Status: String, Codable, Equatable, Sendable {
        case online
        case warning
        case offline
    }

    public let id: String
    public let name: String
    public let role: Role
    public let status: Status
    public let operatingSystem: String?
    public let primaryAddress: String?
    public let magicDNSName: String?
    public let lastSeen: Date?
    public let services: [TailnetService]
    public let diagnostics: TailnetHostDiagnostics?
    /// How this Mac currently reaches an online peer; nil for this device and offline hosts.
    public let connection: TailnetConnection?
    public let keyExpiry: Date?
    /// The node's own health from its tailopsd collector, when TailOps reads one.
    public let health: TailnetNodeHealth?

    /// Online hosts whose node key expires within this window show as warnings.
    public static let keyExpiryWarningInterval: TimeInterval = 7 * 24 * 60 * 60

    public init(
        id: String,
        name: String,
        role: Role,
        status: Status,
        operatingSystem: String?,
        primaryAddress: String?,
        magicDNSName: String?,
        lastSeen: Date?,
        services: [TailnetService],
        diagnostics: TailnetHostDiagnostics? = nil,
        connection: TailnetConnection? = nil,
        keyExpiry: Date? = nil,
        health: TailnetNodeHealth? = nil
    ) {
        self.id = id
        self.name = name
        self.role = role
        self.status = status
        self.operatingSystem = operatingSystem
        self.primaryAddress = primaryAddress
        self.magicDNSName = magicDNSName
        self.lastSeen = lastSeen
        self.services = services
        self.diagnostics = diagnostics
        self.connection = connection
        self.keyExpiry = keyExpiry
        self.health = health
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, role, status, operatingSystem, primaryAddress, magicDNSName
        case lastSeen, services, diagnostics, connection, keyExpiry, health
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        role = try container.decode(Role.self, forKey: .role)
        status = try container.decode(Status.self, forKey: .status)
        operatingSystem = try container.decodeIfPresent(String.self, forKey: .operatingSystem)
        primaryAddress = try container.decodeIfPresent(String.self, forKey: .primaryAddress)
        magicDNSName = try container.decodeIfPresent(String.self, forKey: .magicDNSName)
        lastSeen = try container.decodeIfPresent(Date.self, forKey: .lastSeen)
        services = try container.decodeIfPresent([TailnetService].self, forKey: .services) ?? []
        diagnostics = try container.decodeIfPresent(TailnetHostDiagnostics.self, forKey: .diagnostics)
        // The app and widget can briefly run different builds; an unknown route must not
        // make the whole snapshot unreadable.
        connection = try? container.decodeIfPresent(TailnetConnection.self, forKey: .connection)
        keyExpiry = try container.decodeIfPresent(Date.self, forKey: .keyExpiry)
        health = try? container.decodeIfPresent(TailnetNodeHealth.self, forKey: .health)
    }

    public func withDiagnostics(_ diagnostics: TailnetHostDiagnostics?) -> TailnetHost {
        TailnetHost(
            id: id,
            name: name,
            role: role,
            status: status,
            operatingSystem: operatingSystem,
            primaryAddress: primaryAddress,
            magicDNSName: magicDNSName,
            lastSeen: lastSeen,
            services: services,
            diagnostics: diagnostics,
            connection: connection,
            keyExpiry: keyExpiry,
            health: health
        )
    }

    /// Attaches a node health reading; fresh warnings make an online host a warning.
    public func withHealth(_ health: TailnetNodeHealth?) -> TailnetHost {
        let hasActiveWarnings = !(health?.activeWarnings.isEmpty ?? true)
        return TailnetHost(
            id: id,
            name: name,
            role: role,
            status: status == .online && hasActiveWarnings ? .warning : status,
            operatingSystem: operatingSystem,
            primaryAddress: primaryAddress,
            magicDNSName: magicDNSName,
            lastSeen: lastSeen,
            services: services,
            diagnostics: diagnostics,
            connection: connection,
            keyExpiry: keyExpiry,
            health: health
        )
    }
}

public enum TailnetConnection: Codable, Equatable, Sendable {
    case direct
    case derp(region: String)
    case peerRelay
    /// Online, but no WireGuard session is active right now; Tailscale connects on demand.
    case idle

    public var label: String {
        switch self {
        case .direct:
            return "Direct"
        case .derp(let region):
            return "DERP \(region)"
        case .peerRelay:
            return "Peer relay"
        case .idle:
            return "Idle"
        }
    }
}

public struct TailnetService: Codable, Equatable, Sendable {
    public let label: String
    public let url: URL

    public init(label: String, url: URL) {
        self.label = label
        self.url = url
    }
}

public struct TailnetHostDiagnostics: Codable, Equatable, Sendable {
    public let ping: TailnetPingSummary?

    public init(ping: TailnetPingSummary? = nil) {
        self.ping = ping
    }
}

public struct TailnetSnapshot: Codable, Equatable, Sendable {
    public let hosts: [TailnetHost]
    public let generatedAt: Date
    /// Tailnet-wide state from the same status read; nil for snapshots saved by older builds.
    public let health: TailnetHealth?
    /// Whether the app is set up to start an agent, so the widget knows to show Fix.
    public var offersFix: Bool?

    public init(
        hosts: [TailnetHost],
        generatedAt: Date = Date(),
        health: TailnetHealth? = nil,
        offersFix: Bool? = nil
    ) {
        self.hosts = hosts
        self.generatedAt = generatedAt
        self.health = health
        self.offersFix = offersFix
    }

    public func withHosts(_ hosts: [TailnetHost]) -> TailnetSnapshot {
        TailnetSnapshot(hosts: hosts, generatedAt: generatedAt, health: health, offersFix: offersFix)
    }
}

public struct TailnetHealth: Codable, Equatable, Sendable {
    /// Tailscale's backend state, such as `Running`, `Stopped`, or `NeedsLogin`.
    public let backendState: String
    public let warnings: [String]
    public let exitNode: TailnetExitNode?
    public let tailnetName: String?

    public init(
        backendState: String,
        warnings: [String] = [],
        exitNode: TailnetExitNode? = nil,
        tailnetName: String? = nil
    ) {
        self.backendState = backendState
        self.warnings = warnings
        self.exitNode = exitNode
        self.tailnetName = tailnetName
    }

    public var isRunning: Bool {
        backendState == "Running"
    }

    /// A short sentence for a non-running backend, or nil while running.
    public var backendProblem: String? {
        switch backendState {
        case "Running":
            return nil
        case "Stopped":
            return "Tailscale is turned off"
        case "NeedsLogin":
            return "Tailscale needs you to log in"
        case "NeedsMachineAuth":
            return "This Mac is waiting for admin approval"
        case "Starting", "NoState":
            return "Tailscale is starting"
        default:
            return "Tailscale is \(backendState)"
        }
    }
}

public struct TailnetExitNode: Codable, Equatable, Sendable {
    public let name: String
    /// For location-aware exit nodes such as Mullvad, e.g. "Miami, FL".
    public let location: String?

    public init(name: String, location: String? = nil) {
        self.name = name
        self.location = location
    }

    public var displayName: String {
        location ?? name
    }
}

/// Which hosts a widget shows, and in what order: those that need attention, online peers,
/// this device, then peers that went offline in the last week, latest first. Offline hosts
/// that are not shown are only counted.
public struct TailnetWidgetHostLayout: Equatable, Sendable {
    public static let recentlyOfflineInterval: TimeInterval = 7 * 24 * 60 * 60

    public let visibleHosts: [TailnetHost]
    public let hiddenOfflineCount: Int

    public init(hosts: [TailnetHost], limit: Int, at date: Date = Date()) {
        visibleHosts = hosts
            .compactMap { host in Self.group(of: host, at: date).map { (group: $0, host: host) } }
            .sorted { left, right in
                if left.group != right.group {
                    return left.group.rawValue < right.group.rawValue
                }
                if left.group == .recentlyOffline,
                   let leftSeen = left.host.lastSeen, let rightSeen = right.host.lastSeen, leftSeen != rightSeen {
                    return leftSeen > rightSeen
                }
                return left.host.name.localizedStandardCompare(right.host.name) == .orderedAscending
            }
            .prefix(max(limit, 0))
            .map(\.host)

        let isOffline = { (host: TailnetHost) in host.status == .offline }
        hiddenOfflineCount = hosts.filter(isOffline).count - visibleHosts.filter(isOffline).count
    }

    private enum Group: Int {
        case needsAttention, onlinePeer, thisDevice, recentlyOffline
    }

    /// Nil for a peer that has been offline too long to be worth a tile.
    private static func group(of host: TailnetHost, at date: Date) -> Group? {
        if host.hasAttentionIssue(at: date) {
            return .needsAttention
        }
        if host.role == .thisDevice {
            return .thisDevice
        }
        if host.status != .offline {
            return .onlinePeer
        }
        guard let lastSeen = host.lastSeen, date.timeIntervalSince(lastSeen) < recentlyOfflineInterval else {
            return nil
        }
        return .recentlyOffline
    }
}
