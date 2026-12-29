import AppKit
import CoreImage
import SwiftUI
import TailOpsCore
import TailOpsShared

struct TailOpsCompanionSettingsView: View {
    @StateObject private var model: TailOpsCompanionSettingsModel

    init(model: TailOpsCompanionSettingsModel = TailOpsCompanionSettingsModel()) {
        _model = StateObject(wrappedValue: model)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Companion")
                        .font(.title2.weight(.semibold))
                    Text("Receive verification codes from TailOps Android over Tailscale.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                receiverCard
                pairingCard
                statusFooter

                if let errorMessage = model.errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .tailOpsGlassPanel(tint: .orange)
                }

                Spacer(minLength: 0)
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            model.refreshLiveState()
        }
        .task { await model.refreshNotificationPermission() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refreshNotificationPermission() }
        }
    }

    private var receiverCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Android OTP Receiver", systemImage: "iphone.and.arrow.forward")
                    .font(.headline)
                Spacer()
                statusBadge
            }

            Toggle(
                "Listen for verification codes",
                isOn: Binding(
                    get: { model.configuration.isEnabled },
                    set: { model.setEnabled($0) }
                )
            )

            Toggle(
                "Notify me when a code is ready to paste",
                isOn: Binding(
                    get: { model.configuration.copyNotificationsEnabled },
                    set: { model.setCopyNotificationsEnabled($0) }
                )
            )
            .disabled(!model.configuration.isEnabled)

            if model.configuration.isEnabled, model.configuration.copyNotificationsEnabled, model.notificationsBlocked {
                HStack {
                    Label("macOS is blocking TailOps notifications.", systemImage: "bell.slash.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Open Notification Settings") {
                        model.openNotificationSettings()
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(16)
        .tailOpsGlassPanel(tint: .blue)
    }

    @ViewBuilder
    private var statusBadge: some View {
        if model.listenerStatus.isListening {
            let addr = model.listenerStatus.boundAddresses.first(where: { !$0.contains(":") })
                ?? model.listenerStatus.boundAddresses.first
                ?? "tailnet"
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
                Text("Listening · \(addr):\(model.listenerStatus.port)")
                    .font(.caption.monospaced())
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.green.opacity(0.14), in: Capsule())
        } else if model.configuration.isEnabled {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 7, height: 7)
                Text(model.listenerStatus.lastError ?? "Waiting for Tailscale")
                    .font(.caption)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.orange.opacity(0.14), in: Capsule())
        } else {
            Text("Off")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.secondary.opacity(0.12), in: Capsule())
        }
    }

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Pairing", systemImage: "qrcode")
                    .font(.headline)
                Spacer()
                if model.configuration.isPaired {
                    Button(model.showsPairingQR ? "Hide QR" : "Show QR") {
                        model.showsPairingQR.toggle()
                    }
                    .controlSize(.small)
                }
            }

            if model.configuration.isPaired {
                if model.showsPairingQR {
                    if let qr = model.pairingQRImage() {
                        TailOpsQRCodeView(image: qr)
                    } else {
                        Text("Tailscale IP unavailable. Connect Tailscale to generate a pairing QR code.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        model.copyPairingLink()
                    } label: {
                        Label(
                            model.didCopyPairingLink ? "Copied" : "Copy Pairing Link",
                            systemImage: model.didCopyPairingLink ? "checkmark" : "doc.on.doc"
                        )
                    }

                    Button("Rotate Key") {
                        model.generateOrRotatePairing()
                    }

                    Spacer()

                    Button("Unpair", role: .destructive) {
                        model.unpair()
                    }
                }
            } else {
                Button("Generate Pairing Key") {
                    model.generateOrRotatePairing()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .tailOpsGlassPanel(tint: .cyan)
    }

    private var statusFooter: some View {
        HStack(spacing: 10) {
            Image(systemName: "clock")
                .foregroundStyle(.secondary)
            if let last = model.lastEvent {
                let actionText = last.kind == "ping"
                    ? "Ping verified"
                    : (last.isTest ? "Test code copied" : "Code copied")
                Text("\(actionText) · \(last.source) · ")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                + Text(last.receivedAt, style: .relative)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                + Text(" ago")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("No companion events received yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .tailOpsGlassPanel(tint: .blue)
    }
}

enum TailOpsQRCode {
    static func image(for text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let rep = NSCIImageRep(ciImage: output.transformed(by: CGAffineTransform(scaleX: 8, y: 8)))
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

/// A QR code on white, centered in its panel.
struct TailOpsQRCodeView: View {
    let image: NSImage

    var body: some View {
        Image(nsImage: image)
            .interpolation(.none)
            .resizable()
            .scaledToFit()
            .frame(width: 176, height: 176)
            .padding(12)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .frame(maxWidth: .infinity)
    }
}
