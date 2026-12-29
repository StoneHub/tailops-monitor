import AppKit
import SwiftUI
import TailOpsCore
import TailOpsShared

@MainActor
final class TailOpsHostDetailsWindowController {
    static let shared = TailOpsHostDetailsWindowController()

    var refreshHandler: (@MainActor () async -> Void)?

    private var window: NSWindow?
    private var hostingController: NSHostingController<TailOpsHostDetailsView>?
    private var model: TailOpsHostDetailsModel?

    private init() {}

    func show(hostID: String) {
        let model = self.model ?? TailOpsHostDetailsModel(refreshHandler: refreshHandler)
        model.refreshHandler = refreshHandler
        model.select(hostID: hostID)
        self.model = model

        let view = TailOpsHostDetailsView(model: model)
        if let window, let hostingController {
            hostingController.rootView = view
            window.title = windowTitle(for: model)
            show(window)
            return
        }

        let hostingController = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hostingController)
        window.title = windowTitle(for: model)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace]
        window.setContentSize(NSSize(width: 500, height: 490))
        window.minSize = NSSize(width: 420, height: 360)
        window.isReleasedWhenClosed = false
        window.center()

        self.hostingController = hostingController
        self.window = window
        show(window)
    }

    private func windowTitle(for model: TailOpsHostDetailsModel) -> String {
        if let name = model.host?.name {
            return "TailOps — \(name)"
        }
        return "TailOps Host Details"
    }

    private func show(_ window: NSWindow) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }
}

@MainActor
final class TailOpsHostDetailsModel: NSObject, ObservableObject {
    @Published private(set) var hostID: String
    @Published private(set) var host: TailnetHost?
    @Published private(set) var actionConfiguration: TailnetActionConfiguration = TailnetActionConfiguration()
    @Published private(set) var snapshotGeneratedAt: Date?
    @Published private(set) var isRefreshing = false
    @Published private(set) var copiedBadgeText: String?

    var refreshHandler: (@MainActor () async -> Void)?

    private let tailnetStore: any TailnetStateStoring
    private let settingsStore: any TailOpsSettingsStoring
    private var copyFeedbackTask: Task<Void, Never>?

    init(
        hostID: String = "",
        tailnetStore: any TailnetStateStoring = SharedSnapshotStore(),
        settingsStore: any TailOpsSettingsStoring = SharedSnapshotStore(),
        refreshHandler: (@MainActor () async -> Void)? = nil
    ) {
        self.hostID = hostID
        self.tailnetStore = tailnetStore
        self.settingsStore = settingsStore
        self.refreshHandler = refreshHandler
        super.init()
        reloadFromStore()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSnapshotDidUpdate(_:)),
            name: .tailOpsSnapshotDidUpdate,
            object: nil
        )
    }

    deinit {
        copyFeedbackTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    @objc nonisolated private func handleSnapshotDidUpdate(_ notification: Notification) {
        let snapshot = notification.object as? TailnetSnapshot
        Task { @MainActor [weak self, snapshot] in
            guard let self else { return }
            if let snapshot {
                self.apply(snapshot: snapshot)
            } else {
                self.reloadFromStore()
            }
        }
    }

    func select(hostID: String) {
        self.hostID = hostID
        copiedBadgeText = nil
        reloadFromStore()
    }

    func reloadFromStore() {
        actionConfiguration = (try? settingsStore.loadActionConfiguration()) ?? TailnetActionConfiguration()
        guard let snapshot = try? tailnetStore.load() else {
            host = nil
            snapshotGeneratedAt = nil
            return
        }
        apply(snapshot: snapshot)
    }

    func apply(snapshot: TailnetSnapshot) {
        snapshotGeneratedAt = snapshot.generatedAt
        guard !hostID.isEmpty else {
            host = nil
            return
        }
        host = snapshot.hosts.first(where: { $0.id == hostID })
            ?? snapshot.hosts.first(where: { $0.name.caseInsensitiveCompare(hostID) == .orderedSame })
    }

    var diagnosticDetailsText: String {
        guard let host else { return "" }
        return host.diagnosticDetailsText()
    }

    var sshTarget: String? {
        guard let host else { return nil }
        let actions = HostActionCatalog(configuration: actionConfiguration).actions(for: host)
        return actions.first(where: { $0.kind == .ssh })?.value
    }

    func copyDetails() {
        let text = diagnosticDetailsText
        guard !text.isEmpty else { return }
        copyToPasteboard(text, feedback: "Copied details")
    }

    func copyUnit(_ unit: String) {
        copyToPasteboard(unit, feedback: "Copied \(unit)")
    }

    func copyIP() {
        guard let address = host?.primaryAddress else { return }
        copyToPasteboard(address, feedback: "Copied IP")
    }

    func openSSH() {
        guard let target = sshTarget?.trimmingCharacters(in: .whitespacesAndNewlines),
              !target.isEmpty,
              let sshURL = URL(string: "ssh://\(target)")
        else { return }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        if let terminalURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            NSWorkspace.shared.open([sshURL], withApplicationAt: terminalURL, configuration: configuration)
        } else {
            NSWorkspace.shared.open(sshURL, configuration: configuration)
        }
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let refreshHandler = self.refreshHandler {
                await refreshHandler()
            } else {
                NotificationCenter.default.post(
                    name: Notification.Name(TailOpsRefreshSignal.notificationName),
                    object: nil
                )
            }
            self.reloadFromStore()
            self.isRefreshing = false
        }
    }

    private func copyToPasteboard(_ value: String, feedback: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedBadgeText = feedback
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.copiedBadgeText = nil
        }
    }
}

struct TailOpsHostDetailsView: View {
    @ObservedObject var model: TailOpsHostDetailsModel
    @ObservedObject var fixStarter = HostFixStarter.shared
    @State private var showsDetailsPreview = false

    var body: some View {
        ZStack {
            TailOpsWindowBackground()

            if let host = model.host {
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            hostHeader(host)

                            let issues = host.attentionIssues()
                            if !issues.isEmpty {
                                issuesPanel(host: host, issues: issues)
                            }

                            if let health = host.health {
                                healthPanel(health)
                            }

                            detailsPreviewPanel
                        }
                        .padding(20)
                    }

                    Divider()

                    footerToolbar(host)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(.ultraThinMaterial)
                }
            } else {
                ContentUnavailableView(
                    "Host unavailable",
                    systemImage: "network.slash",
                    description: Text("This host is not in the current snapshot.")
                )
                .padding(24)
            }
        }
        .frame(minWidth: 420, minHeight: 340)
    }

    private func hostHeader(_ host: TailnetHost) -> some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                Circle()
                    .fill(statusColor(for: host).opacity(0.2))
                    .frame(width: 38, height: 38)
                Image(systemName: statusSymbol(for: host))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(statusColor(for: host))
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(host.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)

                    Text(statusTitle(for: host))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(statusColor(for: host))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(statusColor(for: host).opacity(0.14), in: Capsule())
                }

                let meta = metadataLine(for: host)
                if !meta.isEmpty {
                    Text(meta)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 0)
        }
    }

    private func issuesPanel(host: TailnetHost, issues: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Issues", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Spacer()
                if fixStarter.isAvailable {
                    fixButton(host)
                }
            }

            if let failure = fixStarter.failure(for: host) {
                Text("Fix did not start. \(failure)")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(issues, id: \.self) { issue in
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: "circle.fill")
                            .font(.system(size: 5))
                            .foregroundStyle(.orange)
                            .padding(.top, 5)
                        Text(issue)
                            .font(.callout)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            failedUnitList("Failed systemd units", host.health?.failedUnits ?? [])
            failedUnitList("Failed user services", host.health?.failedUserUnits ?? [])
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tailOpsGlassPanel(tint: .orange)
    }

    private func fixButton(_ host: TailnetHost) -> some View {
        let isStarting = fixStarter.starting.contains(host.id)
        return Button {
            Task { await fixStarter.start(host) }
        } label: {
            Label(isStarting ? "Starting…" : "Fix", systemImage: "wrench.and.screwdriver")
        }
        .buttonStyle(.borderedProminent)
        .disabled(isStarting)
        .help("Starts a T3 Code thread about this host. The agent looks first and asks before it changes anything.")
    }

    @ViewBuilder
    private func failedUnitList(_ title: String, _ units: [String]) -> some View {
        if !units.isEmpty {
            Divider()
                .padding(.vertical, 2)

            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(units, id: \.self) { unit in
                    HStack(spacing: 8) {
                        Text(unit)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                        Button {
                            model.copyUnit(unit)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("Copy unit name")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                }
            }
        }
    }

    private func healthPanel(_ health: TailnetNodeHealth) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Host Health", systemImage: "heart.text.square")
                    .font(.headline)
                Spacer()
                HStack(spacing: 4) {
                    if health.isStale {
                        Text("Stale")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                    Text(health.observedAt, style: .relative)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Text("ago")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            let metrics = healthMetrics(for: health)
            if !metrics.isEmpty {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                    alignment: .leading,
                    spacing: 8
                ) {
                    ForEach(metrics, id: \.label) { metric in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(metric.label)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(metric.value)
                                .font(.callout.monospaced().weight(.medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tailOpsGlassPanel(tint: .blue)
    }

    private var detailsPreviewPanel: some View {
        DisclosureGroup(isExpanded: $showsDetailsPreview) {
            Text(model.diagnosticDetailsText)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
                .padding(.top, 8)
        } label: {
            Text("Agent Details")
                .font(.callout.weight(.medium))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tailOpsGlassPanel(tint: .blue)
    }

    private func footerToolbar(_ host: TailnetHost) -> some View {
        HStack(spacing: 8) {
            Button {
                model.copyDetails()
            } label: {
                Label(
                    model.copiedBadgeText == "Copied details" ? "Copied" : "Copy Details",
                    systemImage: model.copiedBadgeText == "Copied details" ? "checkmark" : "doc.on.doc"
                )
            }
            .buttonStyle(.borderedProminent)

            if model.sshTarget != nil {
                Button {
                    model.openSSH()
                } label: {
                    Label("Open SSH", systemImage: "terminal")
                }
            }

            if host.primaryAddress != nil {
                Button {
                    model.copyIP()
                } label: {
                    Label("Copy IP", systemImage: "doc.on.doc")
                }
            }

            if host.role == .peer, host.operatingSystem?.lowercased() == "android" {
                Button {
                    TailOpsSettingsWindowController.shared.show(section: .phones)
                } label: {
                    Label("Phones", systemImage: "iphone.gen3")
                }
                .help("Connect this phone for wireless debugging")
            }

            Spacer(minLength: 4)

            if let badge = model.copiedBadgeText, badge != "Copied details" {
                Text(badge)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Button {
                model.refresh()
            } label: {
                if model.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            .disabled(model.isRefreshing)
        }
    }

    private struct MetricItem {
        let label: String
        let value: String
    }

    private func healthMetrics(for health: TailnetNodeHealth) -> [MetricItem] {
        var items: [MetricItem] = []
        if let rootDiskUsedRatio = health.rootDiskUsedRatio {
            items.append(MetricItem(label: "Disk /", value: "\(Int((rootDiskUsedRatio * 100).rounded()))% used"))
        }
        if let memoryAvailableRatio = health.memoryAvailableRatio {
            items.append(MetricItem(label: "Memory", value: "\(Int((memoryAvailableRatio * 100).rounded()))% available"))
        }
        if let temperatureCelsius = health.temperatureCelsius {
            items.append(MetricItem(label: "Temp", value: "\(Int(temperatureCelsius.rounded())) °C"))
        }
        if let uptimeSeconds = health.uptimeSeconds {
            items.append(MetricItem(label: "Uptime", value: TailnetHost.formatUptime(uptimeSeconds)))
        }
        return items
    }

    private func metadataLine(for host: TailnetHost) -> String {
        var parts: [String] = []
        if let ip = host.primaryAddress {
            parts.append(ip)
        }
        if let dns = host.magicDNSName, dns != host.primaryAddress {
            parts.append(dns)
        }
        if let connection = host.connection, connection != .idle {
            parts.append(connection.label)
        }
        if host.status != .offline, let latest = host.diagnostics?.ping?.latestLatencyMilliseconds {
            parts.append("\(Int(latest.rounded())) ms")
        }
        return parts.joined(separator: " · ")
    }

    private func statusColor(for host: TailnetHost) -> Color {
        switch host.status {
        case .online:
            return host.health?.isStale == true ? .orange : .green
        case .warning:
            return .orange
        case .offline:
            return .secondary
        }
    }

    private func statusSymbol(for host: TailnetHost) -> String {
        switch host.status {
        case .online:
            return host.health?.isStale == true ? "clock.badge.exclamationmark" : "checkmark.circle.fill"
        case .warning:
            return "exclamationmark.triangle.fill"
        case .offline:
            return "minus.circle.fill"
        }
    }

    private func statusTitle(for host: TailnetHost) -> String {
        switch host.status {
        case .online:
            if host.health?.isStale == true { return "Stale" }
            return host.role == .thisDevice ? "This Mac" : "Online"
        case .warning:
            if !(host.health?.activeWarnings.isEmpty ?? true) { return "Attention" }
            return host.isKeyExpiringSoon() ? "Key expiring" : "Warning"
        case .offline:
            return "Offline"
        }
    }
}

#if DEBUG
#Preview("Host Details — Failed Unit") {
    let host = TailnetHost(
        id: "fcfdev",
        name: "fcfdev",
        role: .peer,
        status: .warning,
        operatingSystem: "linux",
        primaryAddress: "100.64.0.12",
        magicDNSName: "fcfdev.tailnet.ts.net",
        lastSeen: nil,
        services: [],
        diagnostics: TailnetHostDiagnostics(ping: TailnetPingSummary(samples: [
            TailnetPingSample(latencyMilliseconds: 55, route: .direct),
        ])),
        connection: .direct,
        health: TailnetNodeHealth(
            collector: "fcfdev",
            observedAt: Date(timeIntervalSinceNow: -120),
            uptimeSeconds: 195_553,
            memoryAvailableRatio: 0.25,
            rootDiskUsedRatio: 0.45,
            failedUnits: ["openclaw-gateway.service"],
            temperatureCelsius: 37.4,
            warnings: ["1 failed systemd unit"]
        )
    )
    let store = InMemoryTailOpsStore(snapshot: TailnetSnapshot(hosts: [host]))
    TailOpsHostDetailsView(model: TailOpsHostDetailsModel(hostID: "fcfdev", tailnetStore: store))
        .frame(width: 500, height: 440)
}
#endif
