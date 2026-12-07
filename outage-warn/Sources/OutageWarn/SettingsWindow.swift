import AppKit
import OutageCore
import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case schedule = "Schedule"
    case settings = "Settings"

    var id: Self { self }
    var symbol: String { self == .schedule ? "calendar" : "gearshape" }
}

@Observable
private final class SettingsNavigation {
    private var history: [SettingsPane] = [.schedule]
    private var index = 0

    var pane: SettingsPane { history[index] }
    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index + 1 < history.count }

    func select(_ pane: SettingsPane) {
        guard self.pane != pane else { return }
        history = Array(history.prefix(index + 1)) + [pane]
        index += 1
    }

    func back() { if canGoBack { index -= 1 } }
    func forward() { if canGoForward { index += 1 } }
}

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let navigation = SettingsNavigation()

    init(store: OutageStore) {
        let size = NSSize(width: 660, height: 540)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        super.init(window: window)
        window.title = "outage-warn"
        window.minSize = NSSize(width: 580, height: 420)
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        let hosting = NSHostingController(rootView: SettingsView(store: store, navigation: navigation))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        let frameName = "OutageWarnSettings"
        if !window.setFrameUsingName(frameName) {
            window.setContentSize(size)
            window.center()
        }
        window.setFrameAutosaveName(frameName)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func show(_ pane: SettingsPane) {
        navigation.select(pane)
        NSApp.setActivationPolicy(.regular)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        showWindow(nil)
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        Task { @MainActor in
            if window?.isVisible != true { NSApp.setActivationPolicy(.accessory) }
        }
    }
}

private struct SettingsView: View {
    @Bindable var store: OutageStore
    let navigation: SettingsNavigation

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(SettingsPane.allCases, selection: Binding<SettingsPane?>(
                get: { navigation.pane },
                set: { if let pane = $0 { navigation.select(pane) } }
            )) { pane in
                Label(pane.rawValue, systemImage: pane.symbol).tag(pane)
            }
            .listStyle(.sidebar)
            .settingsScrollEdge()
            .navigationTitle("outage-warn")
            .navigationSplitViewColumnWidth(170)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Form {
                switch navigation.pane {
                case .schedule:
                    Section {
                        ScheduleHero(store: store)
                        SuddenOutageControls(store: store)
                        ScheduleDays(store: store)
                        ScheduleFooter(store: store)
                    }
                case .settings:
                    settings
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 8, for: .scrollContent)
            .navigationTitle(navigation.pane.rawValue)
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button("Back", systemImage: "chevron.left", action: navigation.back)
                    .disabled(!navigation.canGoBack)
                Button("Forward", systemImage: "chevron.right", action: navigation.forward)
                    .disabled(!navigation.canGoForward)
            }
        }
    }

    private var settings: some View {
        Group {
            Section("Schedule") {
                Picker("Queue", selection: $store.preferences.queue) {
                    ForEach(ScheduleGrid.queues, id: \.self) { queue in Text(queue).tag(queue) }
                }
                Picker("Polling interval", selection: $store.preferences.pollingMinutes) {
                    ForEach(Preferences.pollingOptions, id: \.self) { Text("\($0) minutes").tag($0) }
                }
            }
            Section("Notifications") {
                LabeledContent("Remind before an outage") {
                    HStack(spacing: 12) {
                        ForEach(ReminderLead.allCases, id: \.self) { lead in
                            Toggle(lead.label, isOn: Binding(
                                get: { store.preferences.reminders.contains(lead) },
                                set: { enabled in
                                    if enabled {
                                        store.preferences.reminders.insert(lead)
                                    } else {
                                        store.preferences.reminders.remove(lead)
                                    }
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .accessibilityLabel("Remind \(lead.label) before outage")
                        }
                    }
                }
                Toggle("Schedule change alert", isOn: $store.preferences.scheduleChanges)
                Toggle("Daily summary banner", isOn: $store.preferences.dailySummary)
                if store.preferences.dailySummary {
                    DatePicker("Summary time (Kyiv)", selection: summaryTime, displayedComponents: .hourAndMinute)
                        .environment(\.timeZone, Kyiv.calendar.timeZone)
                }
                Toggle("Play notification sounds", isOn: $store.preferences.sound)
                Button("Send Test Notification", action: store.sendTestNotification)
                if let message = store.notificationMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Startup") {
                Toggle("Launch at Login", isOn: Binding(
                    get: { store.launchAtLogin }, set: store.setLaunchAtLogin
                ))
                if let message = store.loginMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var summaryTime: Binding<Date> {
        Binding(
            get: { Kyiv.date(on: Date(timeIntervalSince1970: 0), atMinute: store.preferences.summaryMinute) },
            set: {
                let components = Kyiv.calendar.dateComponents([.hour, .minute], from: $0)
                store.preferences.summaryMinute = (components.hour ?? 8) * 60 + (components.minute ?? 0)
            }
        )
    }
}

private extension View {
    @ViewBuilder
    func settingsScrollEdge() -> some View {
        if #available(macOS 26.0, *) {
            scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }
}
