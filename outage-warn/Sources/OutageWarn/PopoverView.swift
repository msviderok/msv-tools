import OutageCore
import SwiftUI

extension OutageStatus {
    var appearance: (symbol: String, color: Color, tinted: Bool) {
        switch self {
        case .hidden: ("checkmark.circle.fill", .green, true)
        case .upcoming: ("bolt", .secondary, false)
        case .approaching: ("exclamationmark.triangle.fill", .orange, true)
        case .active, .suddenActive: ("bolt.slash.fill", .red, true)
        }
    }

    var phase: Int {
        switch self {
        case .hidden: 0
        case .upcoming: 1
        case .approaching: 2
        case .active, .suddenActive: 3
        }
    }
}

struct PopoverView: View {
    let store: OutageStore
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 5) {
                Text("outage-warn").font(.system(size: 16, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                icon("Settings", "gearshape", action: openSettings)
                    .keyboardShortcut(",", modifiers: .command)
                icon("Quit outage-warn", "power") { NSApp.terminate(nil) }
                    .keyboardShortcut("q", modifiers: .command)
            }

            ScheduleHero(store: store)
            SuddenOutageControls(store: store)
            Divider()

            ScrollView {
                ScheduleDays(store: store)
                    .padding(.vertical, 1)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(idealHeight: 220, maxHeight: 285)
            .fixedSize(horizontal: false, vertical: true)

            Divider()
            ScheduleFooter(store: store)
        }
        .padding(14)
        .frame(width: 342)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func icon(_ label: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 24)
                .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .accessibilityLabel(label)
        .help(label)
    }
}

struct ScheduleHero: View {
    let store: OutageStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let status = store.status
        let appearance = status.appearance
        let hasStatus = store.todayGrid != nil || store.isSuddenOutageActive
        HStack(spacing: 10) {
            Image(systemName: hasStatus ? appearance.symbol : "bolt")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(hasStatus ? appearance.color : .secondary)
                .frame(width: 32, height: 32)
                .background((hasStatus ? appearance.color : .gray).opacity(0.12), in: .rect(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(hasStatus ? status.title(at: store.now) : unavailableTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .monospacedDigit()
                Text("Queue \(store.preferences.queue) · Kyiv time")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(.primary.opacity(0.055), in: .rect(cornerRadius: 10))
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.85), value: status.phase)
    }

    private var unavailableTitle: String {
        store.isRefreshing ? "Checking the schedule…" : "Today’s schedule unavailable"
    }
}

struct SuddenOutageControls: View {
    let store: OutageStore
    @State private var isEditingEnd = false
    @State private var endDate = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if store.isSuddenOutageActive {
                    Button {
                        if !isEditingEnd {
                            endDate = store.suddenOutage?.end ?? store.now.addingTimeInterval(3600)
                        }
                        isEditingEnd.toggle()
                    } label: {
                        Label("Set ending", systemImage: "clock.badge.checkmark")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                } else {
                    Button {
                        store.startSuddenOutage()
                        isEditingEnd = false
                    } label: {
                        Label("Sudden outage", systemImage: "bolt.slash")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                }

                Button {
                    store.cancelNextOutage()
                } label: {
                    Label("Cancel outage", systemImage: "xmark.circle")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
                .disabled(store.nextCancellableWindow == nil)
                .help(cancelHelpText)
            }

            if store.isSuddenOutageActive && isEditingEnd {
                HStack(spacing: 6) {
                    Text("Ends (Kyiv)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    DatePicker("", selection: $endDate, displayedComponents: .hourAndMinute)
                        .labelsHidden()
                        .controlSize(.small)
                        .environment(\.timeZone, Kyiv.calendar.timeZone)
                    Spacer(minLength: 0)
                    Button("Set") {
                        store.setSuddenOutageEnd(endDate)
                        isEditingEnd = false
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    Button("End now") {
                        store.endSuddenOutageNow()
                        isEditingEnd = false
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(.primary.opacity(0.05), in: .rect(cornerRadius: 8))
            }
        }
    }

    private var cancelHelpText: String {
        guard let target = store.nextCancellableWindow else {
            return "No active or upcoming outage to cancel"
        }
        return "Cancel \(Kyiv.interval(target, on: store.today)) outage"
    }
}

struct ScheduleDays: View {
    let store: OutageStore

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            section("Today", on: store.today, grid: store.todayGrid, timeline: true)
            if let tomorrow = store.tomorrowGrid {
                section("Tomorrow", on: store.tomorrow, grid: tomorrow, timeline: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section(_ heading: String, on day: Date, grid: ScheduleGrid?, timeline: Bool) -> some View {
        let windows = store.scheduledWindows(on: day)
        let activeSudden = timeline && store.isSuddenOutageActive ? store.suddenOutage : nil
        return VStack(alignment: .leading, spacing: 7) {
            Text(heading).font(.system(size: 12, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            if let sudden = activeSudden {
                HStack(spacing: 7) {
                    Circle().fill(Color.red)
                        .frame(width: 5, height: 5).accessibilityHidden(true)
                    Text(suddenLabel(sudden, on: day)).monospacedDigit()
                    Spacer()
                    Text("Sudden").foregroundStyle(Color.red)
                }
                .font(.caption)
                .accessibilityElement(children: .combine)
            }

            if let grid {
                if timeline {
                    TimelineBar(slots: grid.slots(for: store.preferences.queue), now: store.now)
                }
                if windows.isEmpty && activeSudden == nil {
                    Text("No outages scheduled").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(windows) { window in
                        let cancelled = store.cancelledWindows.contains(window)
                        let passed = window.end <= store.now
                        let active = window.start <= store.now && !passed && !cancelled
                        HStack(spacing: 7) {
                            Circle().fill(cancelled || passed ? Color.secondary : active ? .red : .orange)
                                .frame(width: 5, height: 5).accessibilityHidden(true)
                            Text(Kyiv.interval(window, on: day)).monospacedDigit()
                                .strikethrough(cancelled)
                                .foregroundStyle(cancelled || passed ? .secondary : .primary)
                            Spacer()
                            if cancelled {
                                Text("Cancelled").foregroundStyle(.secondary)
                                Button("Undo") { store.restoreCancelledWindow(window) }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(.secondary)
                            } else if passed || active {
                                Text(passed ? "Ended" : "In progress")
                                    .foregroundStyle(active ? Color.red : .secondary)
                            }
                        }
                        .font(.caption)
                        .accessibilityElement(children: .combine)
                    }
                }
            } else if activeSudden == nil {
                Text("No schedule available").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func suddenLabel(_ sudden: SuddenOutage, on day: Date) -> String {
        if let end = sudden.end {
            return Kyiv.interval(OutageWindow(start: sudden.start, end: end), on: day)
        }
        return "\(Kyiv.time(sudden.start))–…"
    }
}

private struct TimelineBar: View {
    let slots: [Bool]
    let now: Date

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geometry in
                let width = geometry.size.width
                let time = Kyiv.calendar.dateComponents([.hour, .minute], from: now)
                let minute = (time.hour ?? 0) * 60 + (time.minute ?? 0)
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4).fill(.primary.opacity(0.08))
                    HStack(spacing: 0) {
                        ForEach(slots.indices, id: \.self) { index in
                            Rectangle()
                                .fill(slots[index] ? Color.orange.opacity(0.75) : .clear)
                                .frame(width: width / 48)
                        }
                    }
                    Capsule().fill(.primary).frame(width: 2, height: 12)
                        .offset(x: max(0, (width - 2) * CGFloat(minute) / 1440))
                }
                .clipShape(.rect(cornerRadius: 4))
            }
            .frame(height: 9)
            HStack {
                Text("00")
                Spacer()
                Text("06")
                Spacer()
                Text("12")
                Spacer()
                Text("18")
                Spacer()
                Text("24")
            }
            .font(.system(size: 9, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        .accessibilityHidden(true)
    }
}

struct ScheduleFooter: View {
    let store: OutageStore

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let error = store.errorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            HStack {
                if let timestamp = store.snapshot?.lastUpdated {
                    Text("Last updated \(timestamp.formatted(.relative(presentation: .named)))")
                        .help(timestamp.formatted(date: .abbreviated, time: .shortened))
                } else {
                    Text("No updates yet")
                }
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { store.refresh(manual: true) }
                    .controlSize(.small)
                    .disabled(store.isRefreshing)
                    .keyboardShortcut("r", modifiers: .command)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}
