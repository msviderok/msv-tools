import AppKit
import Observation
import OutageCore
import ServiceManagement
import UserNotifications

struct Preferences: Codable, Equatable {
    var queue = "3.2"
    var reminders: Set<ReminderLead> = [.minutes30]
    var pollingMinutes = 5
    var scheduleChanges = true
    var dailySummary = false
    var summaryMinute = 8 * 60
    var sound = true

    static let pollingOptions = [2, 5, 10, 15, 30]
}

@Observable
final class OutageStore {
    var preferences: Preferences {
        didSet {
            guard preferences != oldValue else { return }
            save(preferences, key: "preferences")
            tick()
        }
    }
    private(set) var snapshot: ScheduleSnapshot?
    private(set) var now = Date()
    private(set) var isRefreshing = false
    private(set) var errorMessage: String?
    private(set) var notificationMessage: String?
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    private(set) var loginMessage: String?
    private(set) var suddenOutage: SuddenOutage?
    private(set) var cancelledWindows: Set<OutageWindow> = []

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let feed = ScheduleFeed()
    @ObservationIgnored private let notifications = UNUserNotificationCenter.current()
    @ObservationIgnored private var lastAttempt: Date?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var manualRefreshPending = false
    @ObservationIgnored private var ledger: NotificationLedger

    init() {
        preferences = Self.load(Preferences.self, key: "preferences", from: .standard) ?? Preferences()
        snapshot = Self.load(ScheduleSnapshot.self, key: "snapshot", from: .standard)
        suddenOutage = Self.load(SuddenOutage.self, key: "suddenOutage", from: .standard)
        cancelledWindows = Self.load(Set<OutageWindow>.self, key: "cancelledWindows", from: .standard) ?? []
        ledger = NotificationLedger(
            delivered: Self.load([String: Date].self, key: "delivered", from: .standard) ?? [:]
        )
        pruneManualOverrides()
    }

    var today: Date { Kyiv.calendar.startOfDay(for: now) }
    var tomorrow: Date { Kyiv.calendar.date(byAdding: .day, value: 1, to: today)! }
    var todayGrid: ScheduleGrid? { snapshot?.grid(on: today) }
    var tomorrowGrid: ScheduleGrid? { snapshot?.grid(on: tomorrow) }

    func scheduledWindows(on date: Date) -> [OutageWindow] {
        snapshot?.grid(on: date)?.windows(for: preferences.queue, on: date) ?? []
    }

    func windows(on date: Date) -> [OutageWindow] {
        scheduledWindows(on: date).filter { !cancelledWindows.contains($0) }
    }

    var isSuddenOutageActive: Bool {
        suddenOutage?.isActive(at: now) == true
    }

    var nextCancellableWindow: OutageWindow? {
        windows(on: today).first(where: { $0.end > now })
    }

    var status: OutageStatus {
        OutageStatus(
            windows: windows(on: today),
            now: now,
            reminders: preferences.reminders,
            suddenOutage: suddenOutage
        )
    }

    func startSuddenOutage() {
        now = .now
        suddenOutage = SuddenOutage(start: now, end: nil)
        save(suddenOutage, key: "suddenOutage")
    }

    func setSuddenOutageEnd(_ end: Date) {
        now = .now
        guard var current = suddenOutage else { return }
        if end <= now {
            suddenOutage = nil
            defaults.removeObject(forKey: "suddenOutage")
        } else {
            current.end = end
            suddenOutage = current
            save(current, key: "suddenOutage")
        }
    }

    func endSuddenOutageNow() {
        now = .now
        suddenOutage = nil
        defaults.removeObject(forKey: "suddenOutage")
    }

    func cancelNextOutage() {
        now = .now
        guard let target = nextCancellableWindow else { return }
        cancelledWindows.insert(target)
        save(cancelledWindows, key: "cancelledWindows")
    }

    func restoreCancelledWindow(_ window: OutageWindow) {
        now = .now
        cancelledWindows.remove(window)
        save(cancelledWindows, key: "cancelledWindows")
    }

    private func pruneManualOverrides() {
        let filtered = cancelledWindows.filter { $0.end > today }
        if filtered != cancelledWindows {
            cancelledWindows = filtered
            save(filtered, key: "cancelledWindows")
        }
        if let sudden = suddenOutage, let end = sudden.end, end <= now {
            suddenOutage = nil
            defaults.removeObject(forKey: "suddenOutage")
        }
    }

    func start() {
        refresh()
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        Task {
            let settings = await notifications.notificationSettings()
            if settings.authorizationStatus == .notDetermined { _ = await authorizeNotifications() }
        }
    }

    func wake() {
        now = .now
        refresh()
    }

    func refresh(manual: Bool = false) {
        if polling != nil {
            manualRefreshPending = manualRefreshPending || manual
            return
        }
        lastAttempt = .now
        isRefreshing = true
        let previous = snapshot
        polling = Task {
            do {
                let updated = try await feed.fetch(previous: previous, force: manual)
                snapshot = updated
                save(updated, key: "snapshot")
                errorMessage = nil
                if let previous, preferences.scheduleChanges {
                    notifyScheduleChange(updated, comparedTo: previous)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
            polling = nil
            isRefreshing = false
            now = .now
            evaluateNotifications()
            if manualRefreshPending {
                manualRefreshPending = false
                refresh(manual: true)
            }
        }
    }

    private func tick() {
        let previousDay = today
        now = .now
        pruneManualOverrides()
        if today != previousDay || lastAttempt.map({ now.timeIntervalSince($0) >= Double(preferences.pollingMinutes * 60) }) ?? true {
            refresh()
        } else if !isRefreshing {
            evaluateNotifications()
        }
    }

    private func evaluateNotifications() {
        let windowsToday = windows(on: today)
        for window in windowsToday + windows(on: tomorrow) {
            guard let lead = ReminderLogic.checkpoint(for: window, now: now, enabled: preferences.reminders) else { continue }
            let queue = preferences.queue
            let id = ReminderLogic.checkpointID(queue: queue, window: window, lead: lead)
            deliver(
                id: id, title: "Outage approaching",
                body: "Queue \(queue) · \(Kyiv.interval(window, on: window.start)) Kyiv time."
            )
        }
        if preferences.dailySummary {
            let upcoming = ReminderLogic.upcomingSummary(
                windows: windowsToday, now: now, minuteOfDay: preferences.summaryMinute
            )
            if !upcoming.isEmpty {
                let times = upcoming.map { Kyiv.interval($0, on: today) }.joined(separator: ", ")
                deliver(
                    id: ReminderLogic.summaryID(on: today), title: "Today’s outage schedule",
                    body: "Queue \(preferences.queue) · \(times) Kyiv time."
                )
            }
        }
    }

    private func notifyScheduleChange(_ updated: ScheduleSnapshot, comparedTo previous: ScheduleSnapshot) {
        let queue = preferences.queue
        let changes = updated.changes(from: previous, for: queue)
        guard changes.today || changes.tomorrow else { return }
        let changedDays = changes.today && changes.tomorrow ? "Today and tomorrow" : changes.today ? "Today" : "Tomorrow"
        deliver(
            id: "change-\(UUID().uuidString)", title: "Outage schedule changed",
            body: "\(changedDays) · Queue \(queue). Open outage-warn for the updated times."
        )
    }

    func sendTestNotification() {
        Task {
            guard await authorizeNotifications() else { return }
            deliver(
                id: "test-\(UUID().uuidString)", title: "outage-warn",
                body: "Outage notifications are working.", isTest: true
            )
        }
    }

    @discardableResult
    private func authorizeNotifications() async -> Bool {
        do {
            let allowed = try await notifications.requestAuthorization(options: [.alert, .sound])
            notificationMessage = allowed ? nil : "Allow outage-warn in System Settings → Notifications."
            return allowed
        } catch {
            notificationMessage = error.localizedDescription
            return false
        }
    }

    private func deliver(id: String, title: String, body: String, isTest: Bool = false) {
        guard ledger.begin(id) else { return }
        Task {
            var sentAt: Date?
            defer {
                ledger.finish(id, sentAt: sentAt)
                if sentAt != nil { save(ledger.delivered, key: "delivered") }
            }
            let settings = await notifications.notificationSettings()
            guard [.authorized, .provisional].contains(settings.authorizationStatus) else {
                if settings.authorizationStatus == .denied {
                    notificationMessage = "Allow outage-warn in System Settings → Notifications."
                }
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            if preferences.sound { content.sound = .default }
            do {
                try await notifications.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
                sentAt = .now
                if isTest { notificationMessage = "Test notification sent." }
            } catch {
                notificationMessage = error.localizedDescription
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginMessage = SMAppService.mainApp.status == .requiresApproval
                ? "Allow outage-warn in System Settings → Login Items." : nil
        } catch {
            loginMessage = error.localizedDescription
        }
        updateLoginStatus()
    }

    func updateLoginStatus() {
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled || status == .requiresApproval
        if status == .enabled { loginMessage = nil }
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String, from defaults: UserDefaults) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
