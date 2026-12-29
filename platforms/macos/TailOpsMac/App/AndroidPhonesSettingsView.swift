import AppKit
import SwiftUI
import TailOpsCore
import TailOpsShared

/// The Phones page in Settings: Android phones this Mac can use for wireless debugging.
struct AndroidPhonesSettingsView: View {
    @ObservedObject var engine: AndroidPhoneEngine
    @State private var showsDetails: Bool

    init(engine: AndroidPhoneEngine = .shared, showsDetails: Bool = false) {
        self.engine = engine
        _showsDetails = State(initialValue: showsDetails)
    }

    /// Whether this Mac has a use for the page: `adb` is installed, or an Android device is on the tailnet.
    static var isUseful: Bool {
        if ADB.resolve() != nil { return true }
        let hosts = (try? SharedSnapshotStore().load())?.hosts ?? []
        return hosts.contains { $0.operatingSystem?.lowercased() == "android" }
    }

    var body: some View {
        ScrollView { content }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The engine works only while this page is on screen.
        .background(WindowPresence { $0 ? engine.open() : engine.close() })
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            if let problem = engine.problem {
                problemPanel(problem)
            } else {
                // The code has to be in view, so it goes above the phones while it is needed.
                if isPairing { pairingPanel }
                phoneSection("Connected", engine.connectedPhones)
                phoneSection("Available", engine.availablePhones)
                if engine.phones.isEmpty { emptyPanel }
                if !isPairing { pairingPanel }
            }
            detailsPanel
            Spacer(minLength: 0)
        }
        .padding(24)
    }

    private var isPairing: Bool {
        engine.pairingPhase != .idle && engine.pairingPhase != .succeeded
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Phones")
                    .font(.title2.weight(.semibold))
                Text("Connect Android phones to this Mac for wireless debugging.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                engine.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .disabled(engine.isPreparing || engine.isRefreshing)
            .help("Refresh")
            .accessibilityLabel("Refresh phones")
        }
    }

    private func problemPanel(_ problem: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Choose ADB…", action: chooseADB)
                Button("Retry") { engine.retry() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tailOpsGlassPanel(tint: .orange)
    }

    @ViewBuilder
    private func phoneSection(_ title: String, _ phones: [AndroidPhone]) -> some View {
        if !phones.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.headline)
                ForEach(phones) { phone in
                    if phone.id != phones.first?.id { Divider() }
                    AndroidPhoneRow(phone: phone, engine: engine)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .tailOpsGlassPanel(tint: .blue)
        }
    }

    private var emptyPanel: some View {
        HStack(spacing: 10) {
            if engine.isPreparing || engine.refreshCount == 0 {
                ProgressView().controlSize(.small)
                Text("Looking for phones…")
            } else {
                Image(systemName: "iphone.slash")
                Text("No phones found. Turn on Wireless debugging in the phone's Developer options, or pair a new phone below.")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tailOpsGlassPanel(tint: .blue)
    }

    private var pairingPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Pair a phone", systemImage: "qrcode")
                    .font(.headline)
                Spacer()
                switch engine.pairingPhase {
                case .idle, .succeeded:
                    Button("Show QR Code") { engine.startPairing() }
                        .disabled(engine.isPreparing)
                case .failed:
                    Button("Cancel") { engine.cancelPairing() }
                    Button("Retry") { engine.startPairing() }
                        .buttonStyle(.borderedProminent)
                case .scanning, .pairing, .connecting:
                    Button("Cancel") { engine.cancelPairing() }
                }
            }

            if let payload = engine.qrPayload, let code = TailOpsQRCode.image(for: payload) {
                pairingHint("On the phone: Developer options → Wireless debugging → Pair device with QR code.")
                TailOpsQRCodeView(image: code)
                    .accessibilityLabel("Pairing QR code")
            }

            switch engine.pairingPhase {
            case .idle:
                pairingHint("Needed once for each phone. Its Android version must be 11 or newer.")
            case .scanning, .pairing, .connecting:
                pairingProgress
            case .succeeded:
                Label(engine.pairingStatus, systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
            case .failed:
                Label(engine.pairingStatus, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tailOpsGlassPanel(tint: .cyan)
    }

    private func pairingHint(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var pairingProgress: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            pairingHint(engine.pairingStatus)
        }
    }

    private var detailsPanel: some View {
        DisclosureGroup(isExpanded: $showsDetails) {
            VStack(alignment: .leading, spacing: 10) {
                Text(engine.log.isEmpty ? "Nothing logged yet." : engine.log.trimmingCharacters(in: .newlines))
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
                Button("Choose ADB…", action: chooseADB)
            }
            .padding(.top, 8)
        } label: {
            Text("Details")
                .font(.callout.weight(.medium))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tailOpsGlassPanel(tint: .blue)
    }

    private func chooseADB() {
        let panel = NSOpenPanel()
        panel.message = "Choose the adb executable in Android SDK platform-tools."
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // Settings floats, so the panel has to as well.
        panel.level = .modalPanel
        if panel.runModal() == .OK, let url = panel.url { engine.retry(adb: url) }
    }
}

private struct AndroidPhoneRow: View {
    let phone: AndroidPhone
    let engine: AndroidPhoneEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row
            controls
                .padding(.leading, 44)
        }
    }

    private var row: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7)
                    .fill(statusColor.opacity(0.16))
                    .frame(width: 34, height: 30)
                Image(systemName: phone.transport == .usb ? "cable.connector" : "iphone.gen3")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(statusColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(phone.displayName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(phone.detail)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .textSelection(.enabled)
                if let error = phone.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 8)

            if phone.canStar {
                Button {
                    engine.toggleStar(phone.id)
                } label: {
                    Image(systemName: phone.autoConnect ? "star.fill" : "star")
                        .foregroundStyle(phone.autoConnect ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.borderless)
                .help(phone.autoConnect ? "Stop connecting this phone by itself" : "Connect this phone by itself from now on")
                .accessibilityLabel(phone.autoConnect ? "Stop connecting by itself" : "Connect by itself")
            }
            action
        }
    }

    /// The permission of the TailOps phone app, only for a phone whose app asks for it.
    @ViewBuilder
    private var controls: some View {
        switch phone.controls {
        case .notAllowed, .failed:
            Button {
                engine.allowPhoneControls(phone.id)
            } label: {
                Label(
                    phone.controls == .failed ? "Retry Allow Phone Controls" : "Allow Phone Controls",
                    systemImage: "checkmark.seal"
                )
            }
            .controlSize(.small)
            .disabled(phone.isBusy)
            .help("Let the TailOps app on this phone turn wireless debugging on and off")
        case .allowing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Allowing phone controls…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .allowed:
            Label("Phone controls allowed", systemImage: "checkmark.seal.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
        case .unknown, .noApp:
            EmptyView()
        }
    }

    @ViewBuilder
    private var action: some View {
        if phone.isBusy {
            ProgressView()
                .controlSize(.small)
                .frame(minWidth: 76)
        } else if phone.canDisconnect {
            Button("Disconnect") { engine.disconnect(phone.id) }
        } else if !phone.isConnected, phone.transport != .usb {
            Button("Connect") { engine.connect(phone.id) }
        }
    }

    private var statusColor: Color {
        if phone.isConnected { return .green }
        return phone.state == .unauthorized ? .orange : .secondary
    }
}

/// Tells whether the view is in a visible window. SwiftUI's `onDisappear` does not run when an
/// AppKit window closes and keeps its content.
private struct WindowPresence: NSViewRepresentable {
    let changed: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) { view.changed = changed }

    static func dismantleNSView(_ view: Probe, coordinator: ()) {
        view.visibility = nil
        Task { view.settle(false) }
    }

    final class Probe: NSView {
        var changed: (@MainActor (Bool) -> Void)?
        var visibility: NSKeyValueObservation?
        private var isShown = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            visibility = window?.observe(\.isVisible) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.look() }
            }
            look()
        }

        /// Later, because SwiftUI may still be updating the view that this changes.
        private func look() {
            Task { settle(window?.isVisible == true) }
        }

        /// Reports changes only. A page whose window has yet to appear has not gone away.
        func settle(_ isVisible: Bool) {
            guard isVisible != isShown else { return }
            isShown = isVisible
            changed?(isVisible)
        }
    }
}
