import Foundation

public enum ReminderLead: Int, CaseIterable, Codable, Comparable, Sendable {
    case minutes30 = 30
    case hour1 = 60
    case hours2 = 120
    case hours3 = 180

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    public var seconds: TimeInterval { Double(rawValue) * 60 }
    public var label: String { self == .minutes30 ? "30m" : "\(rawValue / 60)h" }
}

public enum ReminderLogic {
    public static func checkpoint(
        for window: OutageWindow, now: Date, enabled: Set<ReminderLead>
    ) -> ReminderLead? {
        let remaining = window.start.timeIntervalSince(now)
        guard remaining > 0 else { return nil }
        // On wake, use the closest elapsed checkpoint for each upcoming outage.
        return enabled.filter { remaining <= $0.seconds }.min()
    }

    public static func upcomingSummary(
        windows: [OutageWindow], now: Date, minuteOfDay: Int
    ) -> [OutageWindow] {
        guard now >= Kyiv.date(on: now, atMinute: minuteOfDay) else { return [] }
        return windows.filter {
            $0.start > now && Kyiv.calendar.isDate($0.start, inSameDayAs: now)
        }
    }

    public static func checkpointID(queue: String, window: OutageWindow, lead: ReminderLead) -> String {
        "checkpoint-\(queue)-\(Int(window.start.timeIntervalSince1970))-"
            + "\(Int(window.end.timeIntervalSince1970))-\(lead.rawValue)"
    }

    public static func summaryID(on day: Date) -> String {
        "summary-\(Int(Kyiv.calendar.startOfDay(for: day).timeIntervalSince1970))"
    }
}

public struct NotificationLedger: Sendable {
    public private(set) var delivered: [String: Date]
    private var submitting: Set<String> = []

    public init(delivered: [String: Date] = [:], now: Date = .now) {
        let oldest = now.addingTimeInterval(-7 * 86_400)
        self.delivered = delivered.filter { $0.value > oldest }
    }

    public mutating func begin(_ id: String) -> Bool {
        delivered[id] == nil && submitting.insert(id).inserted
    }

    public mutating func finish(_ id: String, sentAt: Date?) {
        submitting.remove(id)
        guard let sentAt else { return }
        let oldest = sentAt.addingTimeInterval(-7 * 86_400)
        delivered = delivered.filter { $0.value > oldest }
        delivered[id] = sentAt
    }
}
