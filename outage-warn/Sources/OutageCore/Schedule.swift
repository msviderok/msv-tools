import Foundation

public struct OutageWindow: Codable, Hashable, Sendable, Identifiable {
    public let start: Date
    public let end: Date
    public var id: Self { self }

    public init(start: Date, end: Date) {
        self.start = start
        self.end = end
    }
}

public enum Kyiv {
    public static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Kyiv")!
        return calendar
    }

    public static func time(_ date: Date) -> String {
        let style = Date.FormatStyle(locale: Locale(identifier: "en_GB"), timeZone: calendar.timeZone)
        return date.formatted(style.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }

    public static func interval(_ window: OutageWindow, on day: Date) -> String {
        let end = calendar.isDate(window.end, inSameDayAs: day) ? time(window.end) : "24:00"
        return "\(time(window.start))–\(end)"
    }

    public static func date(on day: Date, atMinute minute: Int) -> Date {
        let start = calendar.startOfDay(for: day)
        if minute == 1440 { return calendar.date(byAdding: .day, value: 1, to: start)! }
        if minute == 0 { return start }
        return calendar.date(
            bySettingHour: minute / 60, minute: minute % 60, second: 0, of: start,
            matchingPolicy: .nextTime, repeatedTimePolicy: .first
        )!
    }
}

public struct ScheduleGrid: Codable, Sendable {
    public static let queues = (1...6).flatMap { ["\($0).1", "\($0).2"] }
    private let rows: [[Bool]]

    init(rows: [[Bool]]) { self.rows = rows }

    public func slots(for queue: String) -> [Bool] {
        guard let row = Self.queues.firstIndex(of: queue) else { return [] }
        return rows[row]
    }

    public func windows(for queue: String, on day: Date) -> [OutageWindow] {
        let slots = slots(for: queue)
        var windows: [OutageWindow] = []
        var start: Int?
        for (index, outage) in (slots + [false]).enumerated() {
            if outage {
                start = start ?? index
            } else if let first = start {
                let from = Kyiv.date(on: day, atMinute: first * 30)
                let to = Kyiv.date(on: day, atMinute: index * 30)
                if from < to { windows.append(OutageWindow(start: from, end: to)) }
                start = nil
            }
        }
        return windows
    }
}

public struct SuddenOutage: Codable, Equatable, Sendable {
    public let start: Date
    public var end: Date?

    public init(start: Date, end: Date? = nil) {
        self.start = start
        self.end = end
    }

    public func isActive(at now: Date) -> Bool {
        start <= now && (end.map { $0 > now } ?? true)
    }
}

public enum OutageStatus: Equatable, Sendable {
    case hidden
    case upcoming(OutageWindow)
    case approaching(OutageWindow)
    case active(OutageWindow)
    case suddenActive(start: Date)

    public init(
        windows: [OutageWindow],
        now: Date,
        reminders: Set<ReminderLead>,
        suddenOutage: SuddenOutage? = nil
    ) {
        if let sudden = suddenOutage, sudden.isActive(at: now) {
            if let end = sudden.end, end > now {
                self = .active(OutageWindow(start: sudden.start, end: end))
            } else {
                self = .suddenActive(start: sudden.start)
            }
            return
        }
        guard let window = windows.first(where: { $0.end > now }) else {
            self = .hidden
            return
        }
        if window.start <= now {
            self = .active(window)
        } else if let longest = reminders.max(), window.start.timeIntervalSince(now) <= longest.seconds {
            self = .approaching(window)
        } else {
            self = .upcoming(window)
        }
    }

    public func title(at now: Date) -> String {
        switch self {
        case .hidden: "All clear"
        case let .upcoming(window): "Next outage at \(Kyiv.time(window.start))"
        case let .approaching(window): "Outage in \(Self.countdown(to: window.start, from: now))"
        case let .active(window): "No power · \(Self.countdown(to: window.end, from: now))"
        case let .suddenActive(start): "No power · since \(Kyiv.time(start))"
        }
    }

    private static func countdown(to end: Date, from now: Date) -> String {
        let minutes = max(1, Int(ceil(end.timeIntervalSince(now) / 60)))
        let hours = minutes / 60
        if hours == 0 { return "\(minutes)m" }
        let remainder = minutes % 60
        return remainder == 0 ? "\(hours)h" : "\(hours)h \(remainder)m"
    }
}
