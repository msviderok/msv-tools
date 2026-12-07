import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import SwiftUI

enum AppActivationPolicy {
    private static var windowCount = 0

    static func enter() {
        windowCount += 1
        if windowCount == 1 { NSApp.setActivationPolicy(.regular) }
    }

    static func leave() {
        guard windowCount > 0 else { return }
        windowCount -= 1
        Task { @MainActor in
            if windowCount == 0 { NSApp.setActivationPolicy(.accessory) }
        }
    }
}

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: SettingsWindowController?
    private var holdsActivation = false

    static func show(store: VoiceStore) {
        let controller = shared ?? SettingsWindowController(store: store)
        shared = controller
        controller.showWindow(nil)
    }

    private init(store: VoiceStore) {
        let initialSize = NSSize(width: 660, height: 480)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        window.title = "T3 Voice Settings"
        window.minSize = NSSize(width: 580, height: 420)
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        let hosting = NSHostingController(rootView: VoiceSettingsView(store: store))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        let frameName = "T3VoiceSettings"
        if !window.setFrameUsingName(frameName) {
            window.setContentSize(initialSize)
            window.center()
        }
        window.setFrameAutosaveName(frameName)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func showWindow(_ sender: Any?) {
        if !holdsActivation {
            AppActivationPolicy.enter()
            holdsActivation = true
        }
        if window?.isMiniaturized == true { window?.deminiaturize(sender) }
        super.showWindow(sender)
        NSApp.activate()
        window?.makeKeyAndOrderFront(sender)
    }

    func windowWillClose(_ notification: Notification) {
        if holdsActivation {
            holdsActivation = false
            AppActivationPolicy.leave()
        }
        Self.shared = nil
    }
}

enum VoicePermission {
    case microphone, inputMonitoring, accessibility

    var title: String {
        switch self {
        case .microphone: "Microphone"
        case .inputMonitoring: "Input Monitoring (Fn ×2)"
        case .accessibility: "Accessibility"
        }
    }

    func openSettings() {
        let pane = switch self {
        case .microphone: "Privacy_Microphone"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .accessibility: "Privacy_Accessibility"
        }
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
        NSWorkspace.shared.open(url)
    }
}

private enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case commands = "Voice Commands"
    case permissions = "Permissions & Status"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .commands: "waveform"
        case .permissions: "checkmark.shield"
        }
    }
}

private struct VoiceSettingsView: View {
    let store: VoiceStore
    @State private var history: [SettingsTab] = [.general]
    @State private var historyIndex = 0
    @State private var draft = VoiceCommands.defaults
    @State private var baseline = VoiceCommands.defaults

    private var tab: SettingsTab { history[historyIndex] }

    private var selection: Binding<SettingsTab?> {
        Binding(get: { tab }, set: { next in
            guard let next, next != tab else { return }
            history = Array(history.prefix(historyIndex + 1)) + [next]
            historyIndex += 1
        })
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(SettingsTab.allCases, selection: selection) { tab in
                Label(tab.rawValue, systemImage: tab.symbol)
                    .tag(tab)
            }
            .listStyle(.sidebar)
            .settingsScrollEdge()
            .safeAreaInset(edge: .bottom) {
                if let version = store.snapshot?.appVersion, !version.isEmpty {
                    Text("T3 Voice v\(version)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }
            }
            .navigationTitle("Settings")
            .frame(minWidth: 185)
            .navigationSplitViewColumnWidth(185)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Form {
                switch tab {
                case .general: generalSections
                case .commands: commandSections
                case .permissions: permissionSections
                }
                if tab != .permissions, let error = store.configError {
                    Text(error).foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 8, for: .scrollContent)
            .navigationTitle(tab.rawValue)
        }
        .navigationTitle("Settings")
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button("Back", systemImage: "chevron.left") { historyIndex -= 1 }
                    .disabled(historyIndex == 0)
                Button("Forward", systemImage: "chevron.right") { historyIndex += 1 }
                    .disabled(historyIndex == history.count - 1)
            }
        }
        .onChange(of: store.snapshot.map(VoiceCommands.init), initial: true) { _, commands in
            guard let commands, !store.isUpdatingConfig else { return }
            for field in VoiceCommands.fields where draft[keyPath: field] == baseline[keyPath: field] {
                draft[keyPath: field] = commands[keyPath: field]
            }
            if draft.silenceMs == baseline.silenceMs { draft.silenceMs = commands.silenceMs }
            baseline = commands
        }
    }

    @ViewBuilder
    private var generalSections: some View {
        @Bindable var store = store
        let snapshot = store.snapshot
        let availableDevices = snapshot?.inputDevices ?? []
        let selectedDevice = snapshot?.inputDevice
        Section("Audio input") {
            Picker("Microphone", selection: Binding(
                get: { selectedDevice },
                set: { device in
                    let input = device.map(ConfigPatch.InputDevice.named) ?? .systemDefault
                    Task { _ = await store.updateConfig(ConfigPatch(inputDevice: input)) }
                }
            )) {
                Text("System Default (Auto)").tag(nil as String?)
                ForEach(availableDevices, id: \.self) { device in
                    Text(device).tag(Optional(device))
                }
                if let selectedDevice, !availableDevices.contains(selectedDevice) {
                    Text("\(selectedDevice) (unavailable)").tag(Optional(selectedDevice))
                }
            }
            .disabled(!store.daemonReachable || store.isUpdatingConfig)
            Button("Refresh Audio Inputs") { store.post("refresh") }
                .disabled(!store.daemonReachable)
        }
        Section("Dictation") {
            Picker("Dictation model", selection: $store.sttModel) {
                ForEach(DictationModel.allCases) { model in
                    Text(model.label).tag(model)
                }
            }
            Toggle("Sound chimes", isOn: $store.soundCuesEnabled)
                .toggleStyle(.switch)
            Toggle("Floating teleprompter", isOn: $store.showTeleprompterHUD)
                .toggleStyle(.switch)
            Button("Reset HUD Position") { store.resetTeleprompterFrame() }
            Toggle("Auto-follow active T3 Code thread", isOn: store.autoFollowActiveThread)
                .toggleStyle(.switch)
                .disabled(!store.daemonReachable || store.isUpdatingConfig)
            Toggle("Auto-mute after send", isOn: store.autoMuteAfterSend)
                .toggleStyle(.switch)
                .disabled(!store.daemonReachable || store.isUpdatingConfig)
        }
        Section("Read Aloud") {
            Toggle("Read aloud when done", isOn: store.readAloudOnComplete)
                .toggleStyle(.switch)
                .disabled(!store.daemonReachable || store.isUpdatingConfig)
            Toggle(isOn: $store.pauseMediaDuringReadAloud) {
                Text("Pause playing media while reading")
                Text("Pauses active YouTube, Music, or Spotify playback and resumes when done.")
            }
            .toggleStyle(.switch)
            Toggle("Pause playing media while dictating", isOn: $store.pauseMediaDuringDictation)
                .toggleStyle(.switch)
            Picker("Accent", selection: $store.speechAccent) {
                ForEach(SpeechAccent.allCases, id: \.self) { accent in
                    Text(accent.title).tag(accent)
                }
            }
            .pickerStyle(.segmented)
            Picker("Voice", selection: $store.speechVoice) {
                ForEach(store.availableSpeechVoices) { voice in
                    Text(voice.title).tag(voice.id)
                }
            }
            .pickerStyle(.menu)
            Picker("Engine", selection: $store.speechEngine) {
                ForEach(SpeechEngine.allCases) { engine in
                    Text(engine.title).tag(engine)
                }
            }
            Picker("Style", selection: $store.speechStyle) {
                ForEach(SpeechStyle.allCases, id: \.self) { style in
                    Text(style.title).tag(style)
                }
            }
            .pickerStyle(.menu)
            LabeledContent("Speed") {
                Slider(value: $store.speechSpeed, in: SpeechSpeaker.speedRange, step: 0.05)
                    .accessibilityLabel("Speed")
                    .frame(width: 120)
                Text("\(store.speechSpeed.formatted(.number.precision(.fractionLength(2))))×")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if store.isSpeaking {
                Button("Stop", action: store.stopSpeaking)
            } else {
                Button("Test Voice", action: store.testVoice)
                    .disabled(!store.daemonReachable)
            }
            if let error = store.speechPlaybackError {
                Text(error).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private var commandSections: some View {
        Section {
            commandRow(.send, text: $draft.send)
            commandRow(.steer, text: $draft.steer)
            commandRow(.clear, text: $draft.clear)
            commandRow(.mute, text: $draft.mute)
            commandRow(.unmute, text: $draft.unmute)
            commandRow(.stop, text: $draft.stop)
            commandRow(.readAloud, text: $draft.readAloud)
        } header: {
            Text("Spoken phrases")
        } footer: {
            Text("Click Learn and speak the phrase naturally. T3 Voice saves how Whisper hears you so commands trigger reliably, even when T3 Code is closed.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(store.snapshot == nil || store.isUpdatingConfig)

        Section("Speech detection") {
            LabeledContent("Trailing Silence") {
                Slider(value: Binding(
                    get: { Double(min(max(draft.silenceMs, 300), 1500)) },
                    set: { draft.silenceMs = Int($0) }
                ), in: 300...1500, step: 50)
                .accessibilityLabel("Trailing Silence")
                .accessibilityValue("\(draft.silenceMs) milliseconds")
                .frame(width: 100)

                Text("\(draft.silenceMs) ms")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 56, alignment: .trailing)
            }
            .disabled(store.snapshot == nil || store.isUpdatingConfig)
        }

        HStack {
            Button("Reset Defaults") { saveCommands(.defaults, replacingAll: true) }
                .disabled(baseline == .defaults && draft == .defaults)
            Spacer()
            Button("Save Commands") { saveCommands(draft) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("s", modifiers: .command)
                .disabled(draft == baseline || !draft.hasValidPhrases)
        }
        .disabled(!store.daemonReachable || store.isUpdatingConfig || store.snapshot == nil)
    }

    private func commandRow(_ command: TriggerCommand, text: Binding<String>) -> some View {
        let isLearningThis = store.learningCommand == command.rawValue
        let isLearningAny = store.learningCommand != nil
        let aliases = store.snapshot?.aliases(for: command) ?? []
        let feedback = store.lastLearnFeedback[command.rawValue]

        return VStack(alignment: .leading, spacing: 6) {
            LabeledContent(command.title) {
                HStack(spacing: 8) {
                    TextField(command.title, text: text)
                        .labelsHidden()
                        .frame(idealWidth: 160, maxWidth: 180)

                    Button {
                        Task { await store.learnTrigger(command: command.rawValue) }
                    } label: {
                        if isLearningThis {
                            HStack(spacing: 5) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("Listening…")
                            }
                            .frame(minWidth: 74)
                        } else {
                            Label("Learn", systemImage: "mic")
                                .frame(minWidth: 58)
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .tint(isLearningThis ? .green : nil)
                    .disabled(!store.daemonReachable || isLearningAny || store.isUpdatingConfig)
                    .accessibilityLabel("Learn \(command.title) phrase")
                    .help("Record 2.5 seconds to learn how Whisper hears your \(command.title.lowercased()) phrase")
                }
            }

            if let feedback {
                Text(feedback.message)
                    .font(.caption)
                    .foregroundStyle(feedback.isError ? Color.orange : Color.secondary)
            }

            if !aliases.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(aliases, id: \.self) { alias in
                        HStack(spacing: 4) {
                            Text(alias)
                                .font(.caption)
                                .lineLimit(1)
                            Button {
                                Task { await store.removeAlias(command: command.rawValue, alias: alias) }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove learned phrase \(alias)")
                            .disabled(!store.daemonReachable || isLearningAny || store.isUpdatingConfig)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.primary.opacity(0.07), in: Capsule())
                    }

                    Button("Clear") {
                        Task { await store.clearAliases(command: command.rawValue) }
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .disabled(!store.daemonReachable || isLearningAny || store.isUpdatingConfig)
                    .accessibilityLabel("Clear all learned phrases for \(command.title)")
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func saveCommands(_ commands: VoiceCommands, replacingAll: Bool = false) {
        let patch = commands.patch(changesFrom: replacingAll ? nil : baseline)
        Task {
            if await store.updateConfig(patch), let snapshot = store.snapshot {
                baseline = VoiceCommands(snapshot)
                draft = baseline
            }
        }
    }

    @ViewBuilder
    private var permissionSections: some View {
        Section("macOS permissions") {
            statusRow(VoicePermission.microphone.title,
                      status: store.microphoneAuthorized ? "Granted" : "Required",
                      available: store.microphoneAuthorized) {
                if store.microphoneStatus == .notDetermined {
                    Button("Request") { Task { _ = await store.requestMicrophoneAccess() } }
                } else {
                    permissionButton(.microphone)
                }
            }

            statusRow(VoicePermission.inputMonitoring.title,
                      status: inputMonitoringStatus,
                      available: store.inputMonitoringAllowed && store.inputMonitoringGranted) {
                if !store.inputMonitoringAllowed {
                    Button("Request") {
                        if !CGRequestListenEventAccess() { VoicePermission.inputMonitoring.openSettings() }
                    }
                }
                permissionButton(.inputMonitoring)
            }

            statusRow(VoicePermission.accessibility.title,
                      status: store.accessibilityGranted ? "Granted" : "Unavailable",
                      available: store.accessibilityGranted) {
                permissionButton(.accessibility)
            }
        }
        Section("Local services") {
            serviceRow("Whisper Server", address: "127.0.0.1:8178", available: store.whisperReachable)
            serviceRow("Voice Daemon", address: "127.0.0.1:8179", available: store.daemonReachable)
            serviceRow("Neural TTS (Qwen3-TTS · :8181)", address: "127.0.0.1:8181", available: store.neuralTTSReachable)
        }
    }

    private var inputMonitoringStatus: String {
        if !store.inputMonitoringAllowed { return "Required" }
        return store.inputMonitoringGranted ? "Granted" : "Shortcut unavailable"
    }

    private func permissionButton(_ permission: VoicePermission) -> some View {
        Button("Open Settings") { permission.openSettings() }
            .accessibilityLabel("Open \(permission.title) settings")
    }

    private func statusRow<Actions: View>(
        _ title: String, status: String, available: Bool, @ViewBuilder actions: () -> Actions
    ) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                statusLabel(status, available: available)
            }
            Spacer()
            actions().controlSize(.small)
        }
    }

    private func serviceRow(_ title: String, address: String, available: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(address)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            statusLabel(available ? "Online" : "Unavailable", available: available)
        }
    }

    private func statusLabel(_ text: String, available: Bool) -> some View {
        Label(text, systemImage: available ? "checkmark.circle.fill" : "exclamationmark.circle")
            .font(.caption)
            .foregroundStyle(available ? Color.green : Color.orange)
    }
}

private struct VoiceCommands: Equatable {
    var send: String
    var steer: String
    var clear: String
    var mute: String
    var unmute: String
    var stop: String
    var readAloud: String
    var silenceMs: Int

    static let defaults = Self(
        send: "go on, mate", steer: "steer", clear: "scratch that",
        mute: "mute", unmute: "unmute", stop: "stop, mate",
        readAloud: "read aloud", silenceMs: 700
    )

    static let fields: [WritableKeyPath<Self, String>] = [
        \.send, \.steer, \.clear, \.mute, \.unmute, \.stop, \.readAloud,
    ]

    var hasValidPhrases: Bool {
        Self.fields.allSatisfy { field in
            !self[keyPath: field].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    func patch(changesFrom original: Self?) -> ConfigPatch {
        ConfigPatch(
            triggerSend: send == original?.send ? nil : send,
            triggerSteer: steer == original?.steer ? nil : steer,
            triggerClear: clear == original?.clear ? nil : clear,
            triggerMute: mute == original?.mute ? nil : mute,
            triggerUnmute: unmute == original?.unmute ? nil : unmute,
            triggerStop: stop == original?.stop ? nil : stop,
            triggerReadAloud: readAloud == original?.readAloud ? nil : readAloud,
            silenceMs: silenceMs == original?.silenceMs ? nil : silenceMs
        )
    }
}

private extension VoiceCommands {
    init(_ snapshot: DaemonSnapshot) {
        self.init(
            send: snapshot.triggerSend, steer: snapshot.triggerSteer,
            clear: snapshot.triggerClear,
            mute: snapshot.triggerMute, unmute: snapshot.triggerUnmute,
            stop: snapshot.triggerStop ?? Self.defaults.stop,
            readAloud: snapshot.triggerReadAloud ?? Self.defaults.readAloud,
            silenceMs: snapshot.silenceMs ?? Self.defaults.silenceMs
        )
    }
}

private struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    nonisolated func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if rowWidth > 0 && rowWidth + spacing + size.width > maxWidth {
                totalHeight += rowHeight + spacing
                maxRowWidth = max(maxRowWidth, rowWidth)
                rowWidth = size.width
                rowHeight = size.height
            } else {
                rowWidth += (rowWidth > 0 ? spacing : 0) + size.width
                rowHeight = max(rowHeight, size.height)
            }
        }
        totalHeight += rowHeight
        maxRowWidth = max(maxRowWidth, rowWidth)
        return CGSize(width: min(maxRowWidth, maxWidth), height: totalHeight)
    }

    nonisolated func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

private extension View {
    @ViewBuilder
    func settingsScrollEdge() -> some View {
        if #available(macOS 26, *) {
            scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            self
        }
    }
}
