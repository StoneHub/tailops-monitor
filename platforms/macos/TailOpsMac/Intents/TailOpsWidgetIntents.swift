import AppIntents
import AppKit
import TailOpsCore
import TailOpsShared
import WidgetKit

public struct CopyTailnetValueIntent: AppIntent {
    public static let title: LocalizedStringResource = "Copy Tailnet Value"
    public static let description = IntentDescription("Copies a configured TailOps value, such as a Tailscale IP address.")
    public static let openAppWhenRun = false

    @Parameter(title: "Value")
    public var value: String

    public init() {
        value = ""
    }

    public init(value: String) {
        self.value = value
    }

    public func perform() async throws -> some IntentResult {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        return .result()
    }
}

public struct RefreshTailOpsWidgetIntent: AppIntent {
    public static let title: LocalizedStringResource = "Refresh TailOps Widget"
    public static let description = IntentDescription("Asks the TailOps app to fetch fresh tailnet status.")
    public static let openAppWhenRun = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        try SharedSnapshotStore().saveRefreshRequest(TailOpsRefreshRequest())
        TailOpsWidgetKind.reloadTimelines()
        // Open only after persisting the request. URL delivery also reaches an
        // already-running host, without relying on a cross-process notification.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        try await NSWorkspace.shared.open(TailOpsRefreshSignal.url, configuration: configuration)
        return .result()
    }
}

public struct FixHostIntent: AppIntent {
    public static let title: LocalizedStringResource = "Fix Host"
    public static let description = IntentDescription("Starts an agent thread about a host's problem.")
    public static let openAppWhenRun = false
    /// Only a click may start an agent, so Shortcuts, Spotlight and Siri do not get to see this.
    public static let isDiscoverable = false

    @Parameter(title: "Host")
    public var hostID: String

    public init() {
        hostID = ""
    }

    public init(hostID: String) {
        self.hostID = hostID
    }

    public func perform() async throws -> some IntentResult {
        try SharedSnapshotStore().saveFixRequest(TailOpsFixRequest(hostID: hostID))
        // The app opens the finished thread itself, so it stays in the background here.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        try await NSWorkspace.shared.open(TailOpsFixSignal.url, configuration: configuration)
        return .result()
    }
}

public struct OpenSSHInTerminalIntent: AppIntent {
    public static let title: LocalizedStringResource = "Open SSH in Terminal"
    public static let description = IntentDescription("Opens an SSH session in Terminal.")
    public static let openAppWhenRun = false

    @Parameter(title: "Host")
    public var host: String

    public init() {
        host = ""
    }

    public init(host: String) {
        self.host = host
    }

    public func perform() async throws -> some IntentResult {
        let target = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty,
              let sshURL = URL(string: "ssh://\(target)")
        else {
            return .result()
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true

        if let terminalURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            try await NSWorkspace.shared.open(
                [sshURL],
                withApplicationAt: terminalURL,
                configuration: configuration
            )
        } else {
            try await NSWorkspace.shared.open(sshURL, configuration: configuration)
        }

        return .result()
    }
}

public struct OpenDashboardURLIntent: AppIntent {
    public static let title: LocalizedStringResource = "Open Dashboard"
    public static let description = IntentDescription("Opens a TailOps dashboard, Screen Sharing, or file-sharing URL.")
    /// Web dashboards plus the Screen Sharing and Finder schemes macOS handles itself;
    /// ssh:// goes through OpenSSHInTerminalIntent instead.
    static let allowedSchemes = HostAction.openableURLSchemes.subtracting(["ssh"])
    public static let openAppWhenRun = false

    @Parameter(title: "URL")
    public var urlString: String

    public init() {
        urlString = ""
    }

    public init(url: URL) {
        urlString = url.absoluteString
    }

    public func perform() async throws -> some IntentResult {
        let target = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: target),
              let scheme = url.scheme?.lowercased(),
              Self.allowedSchemes.contains(scheme)
        else {
            return .result()
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        try await NSWorkspace.shared.open(url, configuration: configuration)
        return .result()
    }
}

public struct OpenTailscaleAppIntent: AppIntent {
    public static let title: LocalizedStringResource = "Open Tailscale"
    public static let description = IntentDescription("Opens the Tailscale macOS app.")
    public static let openAppWhenRun = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        let candidateURLs = [
            URL(fileURLWithPath: "/Applications/Tailscale.app"),
            URL(fileURLWithPath: "/System/Volumes/Data/Applications/Tailscale.app")
        ]

        if let url = candidateURLs.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            NSWorkspace.shared.open(url)
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "io.tailscale.ipn.macsys") {
            NSWorkspace.shared.open(url)
        }

        return .result()
    }
}
