import AppKit
import SwiftUI

struct PopoverView: View {
    let store: VoiceStore
    @State private var isTargetThreadsExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if !store.microphoneAuthorized || !store.inputMonitoringAllowed || !store.inputMonitoringGranted {
                permissions
            }

            if let snapshot = store.snapshot {
                dictation(snapshot)
            } else {
                Text("Waiting for the voice daemon…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            }

            collapsibleDivider
            switches

            if let snapshot = store.snapshot {
                collapsibleDivider
                targetThread(snapshot)
            }

            if let error = store.configError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(14)
        .frame(width: 332)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var collapsibleDivider: some View {
        Rectangle()
            .fill(.primary.opacity(0.08))
            .frame(height: 1)
    }

    private var header: some View {
        let isReady = store.state == .stopped
        let isListening = store.state == .listening
        let isMuted = store.state == .muted

        return HStack(spacing: 5) {
            Text("T3 Voice")
                .font(.system(size: 16, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 4)

            CompactWaveformView(level: store.inputLevel, state: store.state)
                .padding(.trailing, 2)

            Button {
                store.toggleListening()
            } label: {
                Image(systemName: isListening ? "mic.fill" : (isMuted ? "stop.fill" : "mic.fill"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(PopoverButtonStyle(
                fill: isListening ? .green.opacity(0.20) : .primary.opacity(0.06),
                foreground: isListening ? .green : .secondary,
                radius: 6,
                borderColor: isListening ? .green.opacity(0.35) : nil
            ))
            .disabled(!store.daemonReachable)
            .accessibilityLabel(isReady ? "Start Listening" : "Stop Listening")
            .help(isReady ? "Start Listening (⌘L · Fn ×2)" : "Stop Listening (⌘L · Fn ×2)")
            .keyboardShortcut("l", modifiers: .command)

            Button {
                store.post("toggle-mute")
            } label: {
                Image(systemName: isMuted ? "mic.slash.fill" : "mic.slash")
                    .font(.system(size: 11.5, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(PopoverButtonStyle(
                fill: isMuted ? .orange.opacity(0.22) : .primary.opacity(0.06),
                foreground: isMuted ? .orange : .secondary,
                radius: 6,
                borderColor: isMuted ? .orange.opacity(0.38) : nil
            ))
            .disabled(isReady || !store.daemonReachable)
            .accessibilityLabel(isMuted ? "Unmute" : "Mute")
            .help(isMuted ? "Unmute (⇧⌘M)" : "Mute (⇧⌘M)")
            .keyboardShortcut("m", modifiers: [.command, .shift])

            Button {
                (NSApp.currentEvent?.window ?? NSApp.keyWindow)?.orderOut(nil)
                Task { SettingsWindowController.show(store: store) }
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(PopoverButtonStyle(fill: .clear, foreground: .secondary, radius: 6))
            .accessibilityLabel("Settings")
            .help("Settings (⌘,)")
            .keyboardShortcut(",", modifiers: .command)

            Button {
                NSApp.terminate(nil)
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(PopoverButtonStyle(fill: .clear, foreground: .secondary, radius: 6))
            .accessibilityLabel("Quit T3 Voice")
            .help("Quit (⌘Q)")
            .keyboardShortcut("q", modifiers: .command)
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !store.microphoneAuthorized {
                permissionRow("Microphone access needed", permission: .microphone)
            }
            if !store.inputMonitoringAllowed || !store.inputMonitoringGranted {
                permissionRow("Input Monitoring for Fn ×2", permission: .inputMonitoring)
            }
        }
        .padding(8)
        .background(.orange.opacity(0.11), in: .rect(cornerRadius: 9))
    }

    private func permissionRow(_ title: String, permission: VoicePermission) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(title).font(.caption)
            Spacer(minLength: 4)
            Button {
                permission.openSettings()
            } label: {
                Text("Open Settings")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 8)
                    .frame(height: 22)
            }
            .buttonStyle(PopoverButtonStyle(fill: .primary.opacity(0.08), radius: 6, stroke: true))
            .accessibilityLabel("Open \(permission.title) settings")
        }
    }

    private func dictation(_ snapshot: DaemonSnapshot) -> some View {
        let transcript = snapshot.transcriptBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        let activity = Array(snapshot.eventLog.suffix(3).filter { $0 != "Ready" })
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Live dictation")
                    .font(.callout.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if store.isSpeaking {
                    Button("Stop speaking", action: store.stopSpeaking)
                        .font(.caption2.weight(.medium))
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.mini)
                        .keyboardShortcut(.cancelAction)
                }
            }
            if let message = dictationHint(transcript: transcript, snapshot: snapshot) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if !transcript.isEmpty {
                ViewThatFits(in: .vertical) {
                    Text(transcript).fixedSize(horizontal: false, vertical: true)
                    ScrollView {
                        Text(transcript)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .defaultScrollAnchor(.bottom)
                }
                .font(.callout)
                .frame(maxHeight: 67, alignment: .topLeading)
            }
            if !activity.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(activity.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption2)
                            .foregroundStyle(line.hasPrefix("✗") ? Color.red : Color.secondary)
                            .lineLimit(1)
                            .help(line)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func dictationHint(transcript: String, snapshot: DaemonSnapshot) -> String? {
        switch store.state {
        case .stopped: transcript.isEmpty ? "Start listening to dictate." : nil
        case .listening: transcript.isEmpty ? "Say “\(snapshot.triggerSend)” to send." : nil
        case .muted: "Say “\(snapshot.triggerUnmute)” to resume."
        }
    }

    private func targetThread(_ snapshot: DaemonSnapshot) -> some View {
        let firstThreads = Array(snapshot.threads.prefix(4))
        let locked = snapshot.threads.first { $0.id == snapshot.lockedThreadId }
        let rows = if let locked, !firstThreads.contains(locked) {
            Array(firstThreads.prefix(3)) + [locked]
        } else {
            firstThreads
        }
        let summary: String = if snapshot.lockedThreadId == nil {
            if let focused = snapshot.focusedThread {
                "Auto · \(focused.title)"
            } else {
                "Auto"
            }
        } else if let locked {
            locked.title
        } else {
            "Auto"
        }

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                isTargetThreadsExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isTargetThreadsExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    Text("Target thread")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary.opacity(0.9))
                    Spacer(minLength: 4)
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 2)
                .frame(height: 24)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Target thread, \(summary)")
            .accessibilityHint(isTargetThreadsExpanded ? "Collapse target threads" : "Expand target threads")
            .help("Target thread · \(summary)")

            if isTargetThreadsExpanded {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Toggle("Auto", isOn: store.autoFollowActiveThread)
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .font(.caption)
                            .disabled(!store.daemonReachable || store.isUpdatingConfig)
                            .accessibilityLabel("Auto-follow active T3 Code thread")
                            .help("Follow the active T3 Code thread")
                        Spacer()
                        Button {
                            store.post("refresh")
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption.weight(.medium))
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(PopoverButtonStyle(fill: .clear, radius: 6))
                        .disabled(!store.daemonReachable)
                        .accessibilityLabel("Refresh threads")
                        .help("Refresh threads and audio inputs")
                        .keyboardShortcut("r", modifiers: .command)
                    }
                    .padding(.horizontal, 4)

                    if rows.isEmpty {
                        Text("No T3 Code threads detected — prompts copy to clipboard.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 3)
                    } else {
                        ForEach(rows) { thread in
                            threadRow(thread, selected: thread.id == snapshot.lockedThreadId)
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                    shape.fill(.primary.opacity(0.04))
                        .overlay { shape.strokeBorder(.primary.opacity(0.08), lineWidth: 1) }
                }
            }
        }
    }

    private func threadRow(_ thread: T3Thread, selected: Bool) -> some View {
        let status = thread.status
        let active = ["active", "running", "working", "streaming"].contains(status.lowercased())
        return Button {
            store.post("thread", body: thread.id)
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(active ? Color.green : Color.secondary.opacity(0.6))
                    .frame(width: 5, height: 5)
                    .accessibilityHidden(true)
                Text(thread.title)
                    .lineLimit(1)
                    .font(.caption)
                Spacer(minLength: 2)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 23)
            .contentShape(.rect)
        }
        .buttonStyle(PopoverButtonStyle(fill: selected ? .accentColor.opacity(0.11) : .clear, radius: 6))
        .disabled(!store.daemonReachable)
        .accessibilityValue(selected ? "\(status), selected" : status)
        .help("\(thread.title) (\(status))")
    }

    private var switches: some View {
        @Bindable var store = store
        return VStack(alignment: .leading, spacing: 6) {
            switchRow("Floating teleprompter", isOn: $store.showTeleprompterHUD)
            switchRow("Auto-mute after send", isOn: store.autoMuteAfterSend)
                .disabled(!store.daemonReachable || store.isUpdatingConfig)
            switchRow("Read aloud when done", isOn: store.readAloudOnComplete)
                .disabled(!store.daemonReachable || store.isUpdatingConfig)
        }
        .font(.callout)
        .toggleStyle(.switch)
        .controlSize(.mini)
    }

    private func switchRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .accessibilityHidden(true)
            Spacer()
            Toggle(title, isOn: isOn)
                .labelsHidden()
        }
    }
}

private struct CompactWaveformView: View {
    let level: Double
    let state: ListeningState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let barScales: [CGFloat] = [0.45, 0.78, 1.0, 0.72, 0.48]

    var body: some View {
        let amplitude = state == .listening ? min(max(level, 0.14), 1.0) : 0.0
        let barColor: Color = switch state {
        case .listening: .green
        case .muted: .orange.opacity(0.65)
        case .stopped: .secondary.opacity(0.35)
        }

        HStack(spacing: 2) {
            ForEach(barScales.indices, id: \.self) { index in
                let height: CGFloat = switch state {
                case .listening: 3 + 11 * amplitude * barScales[index]
                case .muted: 3.5
                case .stopped: 2.5
                }
                Capsule()
                    .fill(barColor)
                    .frame(width: 2.2, height: height)
            }
        }
        .frame(height: 15)
        .padding(.horizontal, 6)
        .frame(height: 24)
        .background(
            (state == .stopped ? Color.primary.opacity(0.04) : state.tint.opacity(0.11)),
            in: Capsule()
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: amplitude)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: state)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.label)
        .help("Status: \(state.label)")
    }
}

private struct PopoverButtonStyle: ButtonStyle {
    var fill: Color = .primary.opacity(0.06)
    var foreground: Color = .primary
    var radius: CGFloat = 9
    var stroke: Bool = false
    var borderColor: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        Surface(
            configuration: configuration,
            fill: fill,
            foreground: foreground,
            radius: radius,
            stroke: stroke,
            borderColor: borderColor
        )
    }

    private struct Surface: View {
        let configuration: ButtonStyle.Configuration
        let fill: Color
        let foreground: Color
        let radius: CGFloat
        let stroke: Bool
        let borderColor: Color?
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            configuration.label
                .foregroundStyle(foreground)
                .background {
                    shape.fill(fill)
                    if enabled, hovered || configuration.isPressed {
                        shape.fill(.primary.opacity(configuration.isPressed ? 0.14 : 0.07))
                    }
                    if let borderColor {
                        shape.strokeBorder(borderColor, lineWidth: 1)
                    } else if stroke {
                        shape.strokeBorder(.primary.opacity(hovered ? 0.16 : 0.09), lineWidth: 1)
                    }
                }
                .contentShape(shape)
                .opacity(enabled ? 1 : 0.48)
                .onHover { hovered = $0 }
        }
    }
}
