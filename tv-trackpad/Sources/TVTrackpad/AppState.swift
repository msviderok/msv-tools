import AppKit
import Foundation
import Observation
import ServiceManagement

@MainActor
@Observable
final class AppState {
    var isRunning = false
    var connectedClients = 0
    var accessibilityGranted = InputController.isAccessibilityGranted()
    var hasExternalDisplay = false
    var externalDisplayName = ""
    var lockedToTV = false
    var launchAtLogin = false
    var activePort: UInt16 = 8765
    var localIP: String = NetworkUtils.localIPv4Address() ?? "127.0.0.1"
    var errorMessage: String?

    let authToken: String
    private var server: TrackpadServer?
    private var pollTimer: Timer?

    var connectURL: String {
        "http://\(localIP):\(activePort)/?token=\(authToken)"
    }

    var bonjourURL: String {
        "http://\(NetworkUtils.bonjourHostname()):\(activePort)/?token=\(authToken)"
    }

    init() {
        let key = "tv_trackpad_auth_token"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            self.authToken = saved
        } else {
            let newToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
            UserDefaults.standard.set(String(newToken), forKey: key)
            self.authToken = String(newToken)
        }

        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
        refreshSystemState()
        startServer()
        startPolling()
    }

    func startServer() {
        guard !isRunning else { return }
        errorMessage = nil
        let srv = TrackpadServer(port: 8765, authToken: authToken)
        srv.onReady = { [weak self] port in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.activePort != port { self.activePort = port }
                if !self.isRunning { self.isRunning = true }
            }
        }
        srv.onClientCountChanged = { [weak self] count in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.connectedClients != count { self.connectedClients = count }
            }
        }
        srv.onLockStateChanged = { [weak self] locked in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.lockedToTV != locked { self.lockedToTV = locked }
            }
        }
        srv.onError = { [weak self] msg in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.errorMessage = msg
                self.isRunning = false
            }
        }
        self.server = srv
        srv.start()
    }

    func stopServer() {
        server?.stop()
        server = nil
        if isRunning { isRunning = false }
        if connectedClients != 0 { connectedClients = 0 }
    }

    func toggleServer() {
        if isRunning { stopServer() } else { startServer() }
    }

    func setLockedToTV(_ locked: Bool) {
        InputController.shared.setLockedToTV(locked)
        if lockedToTV != locked { lockedToTV = locked }
        server?.broadcastStatus()
    }

    func jumpToTV() {
        InputController.shared.jumpToTV()
    }

    func requestAccessibility() {
        InputController.requestAccessibility()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            errorMessage = "Login item error: \(error.localizedDescription)"
        }
    }

    func copyURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(connectURL, forType: .string)
    }

    private func startPolling() {
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSystemState()
            }
        }
    }

    private func refreshSystemState() {
        let ax = InputController.isAccessibilityGranted()
        var changed = false
        if accessibilityGranted != ax {
            accessibilityGranted = ax
            changed = true
        }

        let info = DisplayManager.shared.currentInfo()
        if hasExternalDisplay != info.hasExternalDisplay {
            hasExternalDisplay = info.hasExternalDisplay
            changed = true
        }
        if externalDisplayName != info.externalDisplayName {
            externalDisplayName = info.externalDisplayName
            changed = true
        }

        let ip = NetworkUtils.localIPv4Address() ?? "127.0.0.1"
        if localIP != ip {
            localIP = ip
        }

        if changed {
            server?.broadcastStatus()
        }
    }
}
