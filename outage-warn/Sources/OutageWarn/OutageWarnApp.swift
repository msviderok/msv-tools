import AppKit
import OutageCore
import SwiftUI
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let store = OutageStore()
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var settings: SettingsWindowController?
    private var wakeObserver: (any NSObjectProtocol)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        UNUserNotificationCenter.current().delegate = self

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        let hosting = NSHostingController(rootView: PopoverView(store: store) { [weak self] in
            self?.showWindow(.settings)
        })
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
        self.popover = popover

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        statusItem = item
        observeStatus()

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.store.wake() }
        }
        store.start()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        store.updateLoginStatus()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow(.schedule)
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }

    private func observeStatus() {
        let (status, title) = withObservationTracking {
            let status = store.status
            return (status, status.title(at: store.now))
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeStatus() }
        }
        guard let statusItem, let button = statusItem.button else { return }
        if status == .hidden {
            if popover?.isShown == true { popover?.performClose(nil) }
            statusItem.isVisible = false
            return
        }

        let appearance = status.appearance
        let image = NSImage(systemSymbolName: appearance.symbol, accessibilityDescription: nil)
        if appearance.tinted {
            button.image = image?.withSymbolConfiguration(.init(paletteColors: [NSColor(appearance.color)]))
            button.image?.isTemplate = false
        } else {
            image?.isTemplate = true
            button.image = image
        }
        button.imagePosition = .imageLeading
        button.title = " " + title
        button.toolTip = "outage-warn · Queue \(store.preferences.queue)"
        button.setAccessibilityLabel("outage-warn, \(title)")
        statusItem.isVisible = true
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let popover, let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func showWindow(_ pane: SettingsPane) {
        popover?.performClose(nil)
        let controller = settings ?? SettingsWindowController(store: store)
        settings = controller
        controller.show(pane)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        await showWindow(.schedule)
    }
}

@main
struct OutageWarnApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { delegate.showSettings() }
                        .keyboardShortcut(",", modifiers: .command)
                }
            }
    }
}

extension AppDelegate {
    func showSettings() { showWindow(.settings) }
}
