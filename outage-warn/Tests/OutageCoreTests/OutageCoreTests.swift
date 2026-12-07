import Foundation
import Testing
@testable import OutageCore

private let day = Kyiv.calendar.date(from: DateComponents(year: 2026, month: 12, day: 7))!

private func at(_ hour: Int, _ minute: Int = 0) -> Date {
    Kyiv.date(on: day, atMinute: hour * 60 + minute)
}

private func window(_ start: Date, _ end: Date) -> OutageWindow {
    OutageWindow(start: start, end: end)
}

@Test func parsesLiveGridAllTwelveQueues() throws {
    let fixture = try #require(Bundle.module.url(
        forResource: "gpv-2026-12-07", withExtension: "png", subdirectory: "Fixtures"
    ))
    let schedule = try GridParser.parse(Data(contentsOf: fixture))
    let expected: [[Range<Int>]] = [
        [24..<30, 36..<42], [27..<33, 39..<45],
        [21..<27, 33..<39, 45..<48], [26..<32, 38..<44],
        [21..<27, 33..<39, 44..<48], [21..<27, 33..<39, 44..<48],
        [26..<32, 38..<44], [16..<21, 32..<38, 44..<48],
        [30..<36, 42..<48], [20..<24, 32..<38, 44..<48],
        [16..<21, 27..<33, 39..<44], [16..<21, 27..<33, 39..<44]
    ]
    for (queue, outages) in zip(ScheduleGrid.queues, expected) {
        let slots = schedule.slots(for: queue)
        #expect(slots.count == 48)
        #expect(slots.indices.filter { slots[$0] } == outages.flatMap { Array($0) })
    }
    #expect(schedule.windows(for: "3.2", on: day) == [
        window(at(10, 30), at(13, 30)), window(at(16, 30), at(19, 30)),
        window(at(22), at(24))
    ])
    #expect(Kyiv.interval(window(at(22), at(24)), on: day) == "22:00–24:00")
}

@Test func rejectsInvalidImage() {
    #expect(throws: GridParser.ParseError.invalidImage) {
        try GridParser.parse(Data([0, 1, 2, 3]))
    }
}

@Test func transitionsAtReminderStartAndEnd() {
    let outage = window(at(15, 30), at(17))
    let reminders: Set<ReminderLead> = [.hour1, .minutes30]
    #expect(OutageStatus(windows: [outage], now: at(14, 29), reminders: reminders) == .upcoming(outage))
    #expect(OutageStatus(windows: [outage], now: at(14, 30), reminders: reminders) == .approaching(outage))
    #expect(OutageStatus(windows: [outage], now: at(15, 29), reminders: []) == .upcoming(outage))
    #expect(OutageStatus(windows: [outage], now: at(15, 30), reminders: reminders) == .active(outage))
    #expect(OutageStatus(windows: [outage], now: at(17), reminders: reminders) == .hidden)
    #expect(OutageStatus.approaching(outage).title(at: at(15, 3)) == "Outage in 27m")
    #expect(OutageStatus.active(outage).title(at: at(15, 48)) == "No power · 1h 12m")
}

@Test func ignoresEndedWindowsWhenChoosingNextStatus() {
    let ended = window(at(8), at(9))
    let next = window(at(12), at(13))
    #expect(OutageStatus(windows: [ended, next], now: at(10), reminders: [.minutes30]) == .upcoming(next))
    #expect(OutageStatus(windows: [], now: at(10), reminders: [.minutes30]) == .hidden)
}

@Test func suddenOutageOverridesStatusAndSupportsManualEnd() {
    let scheduled = window(at(16), at(18))
    let openSudden = SuddenOutage(start: at(11, 15))
    #expect(openSudden.isActive(at: at(11, 30)))
    let openStatus = OutageStatus(
        windows: [scheduled], now: at(11, 30), reminders: [.minutes30], suddenOutage: openSudden
    )
    #expect(openStatus == .suddenActive(start: at(11, 15)))
    #expect(openStatus.title(at: at(11, 30)) == "No power · since 11:15")

    let boundedSudden = SuddenOutage(start: at(11, 15), end: at(13))
    let activeStatus = OutageStatus(
        windows: [scheduled], now: at(11, 30), reminders: [.minutes30], suddenOutage: boundedSudden
    )
    #expect(activeStatus == .active(window(at(11, 15), at(13))))
    #expect(activeStatus.title(at: at(11, 30)) == "No power · 1h 30m")

    let endedStatus = OutageStatus(
        windows: [scheduled], now: at(13), reminders: [.minutes30], suddenOutage: boundedSudden
    )
    #expect(endedStatus == .upcoming(scheduled))
}

@Test func sendsEveryEnabledCheckpointAtItsThreshold() {
    let outage = window(at(15, 30), at(17))
    let enabled = Set(ReminderLead.allCases)
    #expect(ReminderLogic.checkpoint(for: outage, now: at(12, 29), enabled: enabled) == nil)
    #expect(ReminderLogic.checkpoint(for: outage, now: at(12, 30), enabled: enabled) == .hours3)
    #expect(ReminderLogic.checkpoint(for: outage, now: at(13, 30), enabled: enabled) == .hours2)
    #expect(ReminderLogic.checkpoint(for: outage, now: at(14, 30), enabled: enabled) == .hour1)
    #expect(ReminderLogic.checkpoint(for: outage, now: at(15), enabled: enabled) == .minutes30)
    #expect(ReminderLogic.checkpoint(for: outage, now: at(15, 30), enabled: enabled) == nil)
}

@Test func wakeUsesClosestCheckpointAndUpcomingSummaryWindows() {
    let morning = window(at(8, 30), at(9, 30))
    let later = window(at(12), at(13))
    let windows = [morning, later]
    #expect(ReminderLogic.upcomingSummary(windows: windows, now: at(7, 59), minuteOfDay: 480).isEmpty)
    #expect(ReminderLogic.upcomingSummary(windows: windows, now: at(8), minuteOfDay: 480) == windows)
    #expect(ReminderLogic.upcomingSummary(windows: windows, now: at(9), minuteOfDay: 480) == [later])
    #expect(ReminderLogic.upcomingSummary(windows: windows, now: at(12), minuteOfDay: 480).isEmpty)
    #expect(ReminderLogic.upcomingSummary(windows: [], now: at(8), minuteOfDay: 480).isEmpty)
    #expect(ReminderLogic.checkpoint(for: later, now: at(11, 55), enabled: [.hours2, .minutes30]) == .minutes30)
}

@Test func deduplicatesPendingAndDeliveredNotificationsAndRetriesFailures() throws {
    let outage = window(at(12), at(13))
    let id = ReminderLogic.checkpointID(queue: "3.2", window: outage, lead: .minutes30)
    let differentCheckpoint = ReminderLogic.checkpointID(queue: "3.2", window: outage, lead: .hour1)
    var ledger = NotificationLedger(now: at(11, 30))
    let firstSubmission = ledger.begin(id)
    #expect(firstSubmission)
    let concurrentDuplicate = ledger.begin(id)
    #expect(!concurrentDuplicate)
    ledger.finish(id, sentAt: nil)
    let retry = ledger.begin(id)
    #expect(retry)
    ledger.finish(id, sentAt: at(11, 30))
    let deliveredDuplicate = ledger.begin(id)
    #expect(!deliveredDuplicate)
    let secondCheckpoint = ledger.begin(differentCheckpoint)
    #expect(secondCheckpoint)
    let data = try JSONEncoder().encode(ledger.delivered)
    let saved = try JSONDecoder().decode([String: Date].self, from: data)
    var reopened = NotificationLedger(delivered: saved, now: at(11, 45))
    let reopenedDuplicate = reopened.begin(id)
    #expect(!reopenedDuplicate)
    #expect(ReminderLogic.summaryID(on: at(8)) == ReminderLogic.summaryID(on: at(10)))
    #expect(ReminderLogic.summaryID(on: at(8)) != ReminderLogic.summaryID(on: at(24)))
}
