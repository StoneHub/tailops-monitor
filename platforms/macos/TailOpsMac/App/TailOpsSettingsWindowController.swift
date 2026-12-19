import AppKit
import SwiftUI

@MainActor
final class TailOpsSettingsWindowController {
    static let shared = TailOpsSettingsWindowController()

    var preferencesModel: TailOpsPreferencesModel?

    private var window: NSWindow?
    private var hostingController: NSHostingController<TailOpsSettingsView>?

    private init() {}

    func show(
        preferencesModel: TailOpsPreferencesModel? = nil,
        section: TailOpsSettingsView.SettingsSection = .general
    ) {
        if let preferencesModel {
            self.preferencesModel = preferencesModel
        }

        let model = self.preferencesModel ?? TailOpsPreferencesModel()
        let settingsView = TailOpsSettingsView(preferencesModel: model, initialSection: section)

        if let window, let hostingController {
            hostingController.rootView = settingsView
            if section == .companion {
                NotificationCenter.default.post(name: .tailOpsOpenCompanionSettings, object: nil)
            }
            show(window)
            return
        }

        let hostingController = NSHostingController(rootView: settingsView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = "TailOps Settings"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace]
        window.setContentSize(NSSize(width: 980, height: 620))
        window.minSize = NSSize(width: 820, height: 560)
        window.isReleasedWhenClosed = false
        window.center()

        self.hostingController = hostingController
        self.window = window
        show(window)
    }

    private func show(_ window: NSWindow) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }
}
