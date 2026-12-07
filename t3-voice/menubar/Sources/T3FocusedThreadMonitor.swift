import AppKit
import ApplicationServices

final class T3FocusedThreadMonitor {
    var onTitleChanged: ((String?) -> Void)?
    var onProjectChanged: (() -> Void)?
    var onAccessibilityChanged: ((Bool) -> Void)?
    private(set) var project: String?
    private(set) var title: String?

    private var workspaceTokens: [NSObjectProtocol] = []
    private var permissionToken: NSObjectProtocol?
    private var pid: pid_t?
    private var application: AXUIElement?
    private var observer: AXObserver?
    private var window: AXUIElement?

    func start() {
        guard workspaceTokens.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification
        ] {
            workspaceTokens.append(center.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] notification in
                guard let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication)?.processIdentifier else { return }
                MainActor.assumeIsolated {
                    self?.workspaceChanged(name, pid: pid)
                }
            })
        }
        // macOS has no public Accessibility permission-change notification. Activation also rechecks.
        permissionToken = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.accessibility.api"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshApplication() }
        }
        refreshApplication()
    }

    func stop() {
        for token in workspaceTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceTokens.removeAll()
        if let permissionToken {
            DistributedNotificationCenter.default().removeObserver(permissionToken)
        }
        permissionToken = nil
        detachObserver()
    }

    private func workspaceChanged(_ name: Notification.Name, pid: pid_t) {
        if name == NSWorkspace.didTerminateApplicationNotification {
            if pid == self.pid {
                detachObserver()
                refreshApplication()
            }
            return
        }
        if let app = NSRunningApplication(processIdentifier: pid), Self.isT3Code(app) {
            // Prefer the T3 Code instance the user activated over a newly launched background instance.
            if name == NSWorkspace.didActivateApplicationNotification || self.pid == nil {
                refreshApplication(preferred: app)
            }
        } else if observer == nil, name == NSWorkspace.didActivateApplicationNotification {
            refreshApplication()
        }
    }

    private static func isT3Code(_ app: NSRunningApplication) -> Bool {
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.activationPolicy != .prohibited,
              app.bundleIdentifier != "dev.msv.t3-voice" else { return false }
        return app.localizedName?.localizedCaseInsensitiveContains("T3 Code") == true
            || app.bundleIdentifier?.localizedCaseInsensitiveContains("t3") == true
    }

    private func refreshApplication(preferred: NSRunningApplication? = nil) {
        let trusted = AXIsProcessTrusted()
        onAccessibilityChanged?(trusted)
        guard trusted else {
            detachObserver()
            updateTitle(nil)
            return
        }

        let running = NSWorkspace.shared.runningApplications
        let app = preferred
            ?? running.first { $0.isActive && Self.isT3Code($0) }
            ?? running.first { $0.processIdentifier == pid && !$0.isTerminated }
            ?? running.first { !$0.isTerminated && Self.isT3Code($0) }
        guard let app else {
            detachObserver()
            updateTitle(nil)
            return
        }
        if pid != app.processIdentifier {
            detachObserver()
            attachObserver(to: app.processIdentifier)
        }
        refreshWindow()
    }

    private func attachObserver(to pid: pid_t) {
        var created: AXObserver?
        // The callback runs on the main run loop source installed below.
        guard AXObserverCreate(pid, { observer, _, _, context in
            guard let context else { return }
            let monitor = Unmanaged<T3FocusedThreadMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                if monitor.observer == observer {
                    monitor.refreshWindow()
                }
            }
        }, &created) == .success, let created else { return }

        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, 0.2)
        for name in [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification] {
            _ = AXObserverAddNotification(created, app, name as CFString, context)
        }
        self.pid = pid
        application = app
        observer = created
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
    }

    private func detachObserver() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        application = nil
        window = nil
        pid = nil
    }

    private var context: UnsafeMutableRawPointer {
        Unmanaged.passUnretained(self).toOpaque()
    }

    private func refreshWindow() {
        guard let application, let observer else {
            updateTitle(nil)
            return
        }
        let current = [kAXFocusedWindowAttribute, kAXMainWindowAttribute].lazy
            .compactMap { attribute -> AXUIElement? in
                guard let value = Self.attribute(attribute, of: application),
                      CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
                return unsafeDowncast(value, to: AXUIElement.self)
            }
            .first
        if current != window {
            if let window {
                _ = AXObserverRemoveNotification(observer, window, kAXTitleChangedNotification as CFString)
            }
            if let current {
                _ = AXObserverAddNotification(observer, current, kAXTitleChangedNotification as CFString, context)
            }
            window = current
        }
        updateTitle(current.flatMap { Self.attribute(kAXTitleAttribute, of: $0) as? String })
    }

    private static func attribute(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
        else { return nil }
        return value
    }

    private func updateTitle(_ windowTitle: String?) {
        let separator = windowTitle?.range(of: " / ", options: .backwards)
        let titlePart = if let windowTitle, let separator {
            String(windowTitle[separator.upperBound...])
        } else {
            windowTitle
        }
        let projectPart = if let windowTitle, let separator {
            String(windowTitle[..<separator.lowerBound])
        } else {
            nil as String?
        }
        let newTitle = titlePart?.trimmingCharacters(in: .whitespacesAndNewlines)
        let newProject = projectPart?.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldTitle = title
        let oldProject = project
        title = newTitle.flatMap { $0.isEmpty ? nil : $0 }
        project = newProject.flatMap { $0.isEmpty ? nil : $0 }
        if title != oldTitle { onTitleChanged?(title) }
        if project != oldProject { onProjectChanged?() }
    }
}
