import AppKit
import SwiftUI
import TailOpsCore
import TailOpsShared

@MainActor
final class TailOpsAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = TaildropServiceProvider.shared
        NSUpdateDynamicServices()
        TailOpsCompanionReceiverService.shared.start()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Activation is a fallback for a queued request if URL delivery was lost.
        Self.refreshIfRequested()
    }

    func applicationWillTerminate(_ notification: Notification) {
        TailOpsCompanionReceiverService.shared.stop()
        NSAppleEventManager.shared().removeEventHandler(
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach(Self.route)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Self.openSettingsWindow()
        return true
    }

    static func openSettingsWindow() {
        TailOpsSettingsWindowController.shared.show()
    }

    private static func refreshIfRequested() {
        NotificationCenter.default.post(
            name: Notification.Name(TailOpsRefreshSignal.notificationName),
            object: nil
        )
    }

    @objc private func handleGetURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent replyEvent: NSAppleEventDescriptor) {
        guard let urlString = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: urlString)
        else {
            return
        }
        Self.route(url)
    }

    /// The Apple Event handler replaces AppKit's default URL delivery, so both
    /// entry points funnel through this one router.
    private static func route(_ url: URL) {
        guard url.scheme == TailOpsSettingsOpenSignal.url.scheme else { return }
        switch url.host {
        case TailOpsRefreshSignal.url.host:
            refreshIfRequested()
        case TailOpsSettingsOpenSignal.url.host:
            openSettingsWindow()
        case TailOpsHostDetailsSignal.host:
            if let hostID = TailOpsHostDetailsSignal.hostID(from: url) {
                TailOpsHostDetailsWindowController.shared.show(hostID: hostID)
            }
        case TailOpsFixSignal.url.host:
            Task { await HostFixStarter.shared.startRequestedFix() }
        case "companion":
            TailOpsSettingsWindowController.shared.show(section: .companion)
        default:
            return
        }
    }
}

@main
enum TailOpsLauncher {
    static func main() {
        // --status and --mcp never open a window; they answer on stdout and exit with their caller.
        let arguments = CommandLine.arguments
        if arguments.contains("--status") || arguments.contains("--mcp") {
            Task { exit(await AndroidAgentBridge.runCommandLine(arguments)) }
            // The main run loop also carries the Bonjour search that connect uses.
            while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
        }
        TailOpsMacApp.main()
    }
}

struct TailOpsMacApp: App {
    @NSApplicationDelegateAdaptor(TailOpsAppDelegate.self) private var appDelegate
    @StateObject private var monitor: TailnetMonitor
    @StateObject private var preferencesModel: TailOpsPreferencesModel

    init() {
        let store = SharedSnapshotStore()
        let monitor = TailnetMonitor(
            statusProvider: ProcessTailscaleStatusProvider(),
            pingProvider: ProcessTailscalePingProvider(),
            healthProvider: SharedFleetHealthProvider(),
            healthSources: { FleetHealthSettings.sources() },
            offersFix: { HostFixStarter.shared.isAvailable },
            tailnetStore: store,
            requestStore: store
        )
        let preferencesModel = TailOpsPreferencesModel()
        TailOpsSettingsWindowController.shared.preferencesModel = preferencesModel
        TailOpsHostDetailsWindowController.shared.refreshHandler = { [weak monitor] in
            await monitor?.refresh()
        }
        _monitor = StateObject(wrappedValue: monitor)
        _preferencesModel = StateObject(wrappedValue: preferencesModel)
        Task { @MainActor in
            if !(await monitor.refreshIfRequested()) {
                await monitor.refresh()
            }
            monitor.startAutomaticRefresh()
            monitor.startObservingSystemEvents()
        }
    }

    var body: some Scene {
        Settings {
            TailOpsSettingsView(preferencesModel: preferencesModel)
        }
    }
}
