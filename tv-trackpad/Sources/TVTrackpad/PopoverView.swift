import AppKit
import SwiftUI

struct PopoverView: View {
    @Bindable var state: AppState
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    Text("TV Trackpad")
                        .font(.headline)
                }
                Spacer()
                Button {
                    state.toggleServer()
                } label: {
                    Image(systemName: state.isRunning ? "pause.fill" : "play.fill")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .help(state.isRunning ? "Pause server" : "Start server")

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Image(systemName: "power")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .help("Quit TV Trackpad")
            }

            if !state.accessibilityGranted {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Accessibility permission required to move the cursor and send shortcuts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Grant Accessibility Access") {
                        state.requestAccessibility()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
            }

            if let err = state.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            // QR Code
            if state.isRunning {
                VStack(spacing: 8) {
                    if let qr = QRCodeGenerator.generate(from: state.connectURL, size: 170) {
                        Image(nsImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 170, height: 170)
                            .padding(8)
                            .background(.white, in: RoundedRectangle(cornerRadius: 10))
                    }

                    HStack(spacing: 6) {
                        Text("\(state.localIP):\(state.activePort)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Button(copied ? "Copied" : "Copy URL") {
                            state.copyURL()
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                copied = false
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    Text(state.connectedClients > 0
                         ? "\(state.connectedClients) phone connected"
                         : "Scan with Android camera")
                        .font(.caption)
                        .foregroundStyle(state.connectedClients > 0 ? .green : .secondary)
                }
                .frame(maxWidth: .infinity)
            }

            Divider()

            // TV Display Controls
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "tv")
                        .foregroundStyle(state.hasExternalDisplay ? .primary : .secondary)
                    Text(state.hasExternalDisplay ? state.externalDisplayName : "No external TV detected")
                        .font(.subheadline)
                        .foregroundStyle(state.hasExternalDisplay ? .primary : .secondary)
                    Spacer()
                    Button("Jump") {
                        state.jumpToTV()
                    }
                    .controlSize(.small)
                    .disabled(!state.hasExternalDisplay)
                }

                Toggle("Lock cursor to TV", isOn: Binding(
                    get: { state.lockedToTV },
                    set: { state.setLockedToTV($0) }
                ))
                .disabled(!state.hasExternalDisplay)
                .font(.subheadline)

                Toggle("Launch at login", isOn: Binding(
                    get: { state.launchAtLogin },
                    set: { state.setLaunchAtLogin($0) }
                ))
                .font(.subheadline)
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    private var statusColor: Color {
        if !state.isRunning { return .gray }
        if !state.accessibilityGranted { return .orange }
        return state.connectedClients > 0 ? .green : .blue
    }
}
