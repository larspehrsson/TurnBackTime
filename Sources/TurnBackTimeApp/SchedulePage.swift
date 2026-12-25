import SwiftUI
import TurnBackTimeCore

struct SchedulePage: View {
    @Binding var config: BackupConfig
    var isShared = false
    @EnvironmentObject private var model: AppModel

    private var schedule: Schedule? {
        get { config.schedule }
        nonmutating set { config.schedule = newValue }
    }

    /// What the page shows while the schedule is off, so that turning it on again keeps it.
    private var shown: Binding<Schedule> { Binding(get: { schedule ?? Schedule() }, set: { schedule = $0 }) }

    private var kind: Binding<Schedule.Kind?> {
        Binding(get: { schedule?.kind }, set: { new in
            guard let new else { schedule = nil; return }
            schedule = Self.choosing(new, schedule)
        })
    }

    /// Every few hours starts from now unless something else was set, and not at midnight. Otherwise
    /// all computers that back up to the same drive would start at the same time.
    static func choosing(_ kind: Schedule.Kind, _ old: Schedule?, now: Date = Date()) -> Schedule {
        var s = old ?? Schedule()
        if kind == .hours, old?.kind != .hours, s.start == nil {
            let c = Calendar.current.dateComponents([.hour, .minute], from: now)
            s.start = ((c.hour ?? 0) * 60 + (c.minute ?? 0) + 4) / 5 * 5 % 1440
        }
        s.kind = kind
        return s
    }

    var body: some View {
        Form {
            Section {
                Picker("Back up", selection: kind) {
                    Text("Only when you start it").tag(Schedule.Kind?.none)
                    Divider()
                    Text("Every few hours").tag(Schedule.Kind?.some(.hours))
                    Text("Once a day").tag(Schedule.Kind?.some(.daily))
                    Text("Twice a day").tag(Schedule.Kind?.some(.twiceDaily))
                    Text("Every week").tag(Schedule.Kind?.some(.weekly))
                    Text("Every month").tag(Schedule.Kind?.some(.monthly))
                }
                if schedule != nil { ScheduleTimes(schedule: shown) }
            } footer: {
                if schedule != nil {
                    Text("It also runs when TurnBackTime isn't open. If the Mac is asleep, off, or away from the network drive at that time, the backup runs as soon as it can.")
                        .foregroundStyle(.secondary)
                }
            }
            if config.needsAgent(isShared: isShared), model.blocked != Blocked() { BlockedSection(blocked: model.blocked, hasSchedule: config.hasSchedule) }
            if schedule != nil {
                Section {
                    Toggle("Don't start on battery power", isOn: shown.onlyOnPower)
                }
                Section {
                    Picker("Try again", selection: shown.retries) { ForEach([0, 1, 3, 5, 10], id: \.self) { Text($0 == 0 ? "Never" : Format.count($0, "time")).tag($0) } }
                    if shown.wrappedValue.retries > 0 {
                        Picker("Wait first", selection: shown.retryMinutes) { ForEach([5, 10, 30, 60], id: \.self) { Text(Format.count($0, "minute")).tag($0) } }
                    }
                } header: { Text("If a backup fails") } footer: {
                    Text("You get a notification when it still fails after that.").foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("When there is no complete backup", isOn: Binding(get: { config.remindDays > 0 }, set: { config.remindDays = $0 ? 3 : 0 }))
                if config.remindDays > 0 { NumberField(title: "After", unit: "day", value: $config.remindDays, range: 1...365) }
                if isShared { Toggle("When another computer has made none for a week", isOn: $config.watchOthers) }
            } header: { Text("Remind me") } footer: {
                Text("You get a notification once a day until it is solved\(isShared ? ", and about another computer once a week" : "").").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    static func describe(_ s: Schedule) -> String {
        let at = ScheduleTimes.date(s.time).formatted(date: .omitted, time: .shortened)
        switch s.kind {
        case .hours:
            let every = s.hours == 1 ? "Every hour" : "Every \(s.hours) hours"
            return s.firstTime == 0 ? every : every + ", from \(ScheduleTimes.date(s.firstTime).formatted(date: .omitted, time: .shortened))"
        case .daily: return "Every day at \(at)"
        case .twiceDaily: return "Every day at \(at) and \(ScheduleTimes.date(s.secondTime).formatted(date: .omitted, time: .shortened))"
        case .weekly: return ScheduleTimes.week.filter(s.weekdays.contains).map { Calendar.current.shortWeekdaySymbols[$0 - 1] }.formatted(.list(type: .and)) + " at \(at)"
        case .monthly: return "Day \(s.monthDay) of the month at \(at)"
        }
    }
}

/// The days and times of a schedule, for a backup or a cleanup.
struct ScheduleTimes: View {
    @Binding var schedule: Schedule

    var body: some View {
        switch schedule.kind {
        case .hours:
            Picker("Every", selection: $schedule.hours) { ForEach([1, 2, 3, 4, 6, 8, 12], id: \.self) { Text(Format.count($0, "hour")).tag($0) } }
            time("Starting at", Binding(get: { schedule.start ?? 0 }, set: { schedule.start = $0 }))
        case .daily: time("At", $schedule.time)
        case .twiceDaily:
            time("At", $schedule.time)
            time("And at", $schedule.secondTime)
        case .weekly:
            LabeledContent("On") { HStack(spacing: 4) { ForEach(Self.week, id: \.self) { day($0) } } }
            time("At", $schedule.time)
        case .monthly:
            Picker("On day", selection: $schedule.monthDay) { ForEach(1...31, id: \.self) { Text("\($0)").tag($0) } }
            time("At", $schedule.time)
        }
    }

    private func time(_ label: String, _ minutes: Binding<Int>) -> some View {
        DatePicker(label, selection: Binding(
            get: { Self.date(minutes.wrappedValue) },
            set: { let c = Calendar.current.dateComponents([.hour, .minute], from: $0); minutes.wrappedValue = (c.hour ?? 0) * 60 + (c.minute ?? 0) }
        ), displayedComponents: .hourAndMinute)
    }

    private func day(_ n: Int) -> some View {
        Toggle(Calendar.current.shortWeekdaySymbols[n - 1], isOn: Binding(
            get: { schedule.weekdays.contains(n) },
            set: { on in if on { schedule.weekdays.insert(n) } else { schedule.weekdays.remove(n) } }
        )).toggleStyle(.button)
    }

    /// Starting with the day that weeks start with here.
    static var week: [Int] { (0..<7).map { (Calendar.current.firstWeekday - 1 + $0) % 7 + 1 } }

    static func date(_ minutes: Int) -> Date { Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date() }
}

/// Shown when macOS doesn't let us run by ourselves, or say anything.
struct BlockedSection: View {
    var blocked: Blocked
    var hasSchedule: Bool

    var body: some View {
        Section {
            if blocked.background {
                row(hasSchedule ? "The schedule doesn't run" : "Reminders don't work", "TurnBackTime isn't allowed in the background. Turn it on under Login Items & Extensions.", ScheduleAgent.openSettings)
            }
            if blocked.notifications {
                row("You won't hear about problems", "Notifications of TurnBackTime are turned off.", ScheduleAgent.openNotificationSettings)
            }
        }
    }

    private func row(_ title: String, _ text: String, _ open: @escaping () -> Void) -> some View {
        LabeledContent {
            Button("Open System Settings", action: open).fixedSize()
        } label: {
            Label {
                Text(title)
                Text(text).font(.callout).foregroundStyle(.secondary)
            } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
        }
    }
}
