import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let mediaPlayback: MediaPlaybackCoordinator
    let store: VoiceStore
    private lazy var doubleFnMonitor = DoubleFnMonitor(store: store)
    private let services = ServiceManager()
    private var hud: TeleprompterPanelController?
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private let reporter = DaemonFailureReporter()
    private var isTerminating = false

    override init() {
        let mediaPlayback = MediaPlaybackCoordinator()
        self.mediaPlayback = mediaPlayback
        store = VoiceStore(mediaPlayback: mediaPlayback)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        setupStatusPopover()
        let hud = TeleprompterPanelController(store: store)
        self.hud = hud
        store.onResetTeleprompterFrame = { [weak hud] in hud?.resetFrame() }
        store.banner.hudFrame = { [weak hud] in hud?.visibleFrame }
        store.onDaemonRecoveryNeeded = { [weak self] in
            self?.services.recoverDaemonIfNeeded() ?? false
        }
        store.onDaemonLoss = { [weak self] detail in
            guard let self, !self.services.wasExternallyStopped else { return }
            self.reportFailure("Voice daemon disconnected", detail)
        }
        store.onSTTModelChanged = { [weak self] model in
            self?.services.restartSTT(model: model)
        }
        store.startPolling()
        Task { _ = await store.requestMicrophoneAccess() }
        services.start(
            daemonHasConnected: { [weak store] in store?.hasConnected == true },
            onFailure: { [weak self] title, detail in self?.reportFailure(title, detail) }
        )
        doubleFnMonitor.start()
    }

    private func setupStatusPopover() {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        let hosting = NSHostingController(rootView: PopoverView(store: store))
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
        self.popover = popover

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.action = #selector(togglePopover(_:))
            button.target = self
        }
        self.statusItem = item
        observeStatusItem()
    }

    private func observeStatusItem() {
        let state = withObservationTracking {
            (store.state, store.menuBarTitle)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeStatusItem()
            }
        }
        updateStatusButton(state: state.0, title: state.1)
    }

    private func updateStatusButton(state: ListeningState, title: String) {
        guard let button = statusItem?.button else { return }
        let config = NSImage.SymbolConfiguration(paletteColors: [NSColor(state.tint), .labelColor])
        let image = NSImage(systemSymbolName: state.symbolName, accessibilityDescription: "T3 Voice")?
            .withSymbolConfiguration(config)
        image?.isTemplate = state == .stopped
        button.image = image
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        button.title = title.isEmpty ? "" : " \(title)"
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let popover, let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        doubleFnMonitor.stop()
        store.stopPolling()
        mediaPlayback.releaseAll()
        Task {
            await mediaPlayback.waitForPlayback()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        mediaPlayback.releaseAll()
        services.stop()
    }

    private func reportFailure(_ title: String, _ detail: String) {
        reporter.report(title: title, detail: detail, snapshot: store.snapshot,
                        serviceEvents: services.diagnostics, banner: store.banner)
    }
}

@main
struct T3VoiceMenuBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}
