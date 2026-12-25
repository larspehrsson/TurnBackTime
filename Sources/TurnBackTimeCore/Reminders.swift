import Foundation

/// Something about a backup that the user should hear about.
public struct Notice: Equatable {
    public enum Kind: String { case failed, overdue, warnings, other, cleanup, settings, room }

    public var kind: Kind
    public var backup: String
    /// The other computer it is about.
    public var computer: Int64?
    public var title: String
    public var message: String

    /// A newer one takes the place of an older one with the same id.
    public var id: String { Self.id(kind, backup, computer) }
    static func id(_ kind: Kind, _ backup: String, _ computer: Int64? = nil) -> String {
        "\(backup)/\(kind.rawValue)" + (computer.map { "/\($0)" } ?? "")
    }
}

extension Schedule {
    /// Whether a backup should have been made since then. One that was due before the schedule was
    /// set doesn't count.
    func missed(since last: Date, _ now: Date) -> Bool { latest(before: now).map { $0 > last && $0 >= since } ?? false }
}

extension BackupConfig {
    /// Whether anything runs without the user starting it.
    public var hasSchedule: Bool { schedule != nil || cleanupSchedule != nil }

    /// Whether macOS has to start us now and then.
    public var needsAgent: Bool { hasSchedule || remindDays > 0 }

    /// The same when other computers may use this backup as well.
    public func needsAgent(isShared: Bool) -> Bool { needsAgent || isShared && watchOthers }

    /// For how many days nothing was backed up, when that is too long. Nil when all is well.
    func daysLate(since last: Date, _ now: Date, limit: Int) -> Int? {
        let days = Int(now.timeIntervalSince(last) / 86400)
        // A backup that is made once a month isn't late after three days.
        return days >= limit && schedule?.missed(since: last, now) != false ? days : nil
    }

    /// The same, by what the user chose for this Mac.
    public func daysLate(since last: Date, _ now: Date = Date()) -> Int? { remindDays > 0 ? daysLate(since: last, now, limit: remindDays) : nil }
}

extension Computer {
    /// How long another computer can go without a backup before the others say so.
    static let patience = 7

    public func daysLate(since last: Date, _ now: Date = Date()) -> Int? {
        // One that is due gets a day: that computer may be asleep, or waiting until this one is done.
        config.schedule?.missed(since: last, now - 86400) == false ? nil : config.daysLate(since: last, now, limit: Self.patience)
    }
}

extension Home {
    static func lastOnTheDrive(in log: [Activity], _ now: Date) -> Date? {
        log.filter { $0.error == nil && $0.offline != true && !$0.isAhead(of: now) }.map(\.finished).max()
    }

    /// When everything was last on the drive, by the log. If that never happened: when the backup was set up.
    public func lastOnTheDrive(_ name: String, _ log: [Activity]? = nil, _ now: Date = Date()) -> Date {
        if let last = Self.lastOnTheDrive(in: log ?? activities(name), now) { return last }
        var s = stat()
        return stat(folder(name), &s) == 0 ? Date(timeIntervalSince1970: Double(s.born) / 1e9) : Date()
    }
}

extension Backup {
    static let readsAgain = " changed while it was being backed up. The next backup will read it again"

    /// Files and folders in the sources that macOS didn't let us read, from the warnings of a backup.
    public static func notAllowed(in warnings: [String], _ config: BackupConfig) -> [String] {
        var paths: Set<String> = [], attributes: Set<String> = []
        for w in warnings {
            guard let end = [EACCES, EPERM].map({ ": " + String(cString: strerror($0)) }).first(where: w.hasSuffix),
                let start = ["Can't read attributes of ", "Can't open folder ", "Can't list folder ", "Can't open ", "Can't read "].first(where: w.hasPrefix) else { continue }
            let path = String(w.dropFirst(start.count).dropLast(end.count))
            if start.contains("attributes") { attributes.insert(path) } else { paths.insert(path) }
        }
        // What is in such a folder can still be in the backup.
        var s = stat()
        paths.formUnion(attributes.filter { lstat($0, &s) == 0 && s.kind != S_IFDIR })
        let left = config.excludedPaths
        return paths.filter { p in config.sources.contains { p.hasPrefix($0 == "/" ? $0 : $0 + "/") } && !left.contains { p == $0 || p.hasPrefix($0 + "/") } }.sorted()
    }
}

/// Decides what the user hears about one backup, and when. What was said is written down, because
/// every look at the schedule is a new process.
struct Reminders {
    /// Why there was no backup, as far as this look at it knows.
    enum Reason {
        case away(String, waiting: Bool)
        case because(String)
        case unknown
    }

    private struct Memory: Codable, Equatable {
        /// When it was first seen that a backup is late.
        var late: Date?
        /// When the user last heard that there is no backup, and about which failure.
        var said: Date?
        var failure: String?
        /// The same for other computers.
        var others: [String: Date]?
        /// Which backup of this Mac the last look at them was about.
        var seen: Date?
        /// When the user last heard what couldn't be read, and what came up since then.
        var warned: Date?
        var unsaid: [String]?
        /// Whether the user heard that files don't fit on this Mac, since everything was last on the drive.
        var full: Bool?
        /// When that was.
        var room: Date?
        /// When the user last heard that the settings can't be read.
        var settings: Date?
    }

    private static let day = 86400.0
    /// A Mac that was off for a week first gets the chance to connect, and to make its backup.
    static let grace = 3600.0

    private let home: Home
    private let config: BackupConfig
    var now: Date
    private var memory: Memory
    private let before: Memory
    private(set) var notices: [Notice] = []
    /// What isn't true any more, so that it can be taken off the screen.
    private(set) var solved: [String] = []

    init(_ home: Home, _ config: BackupConfig, now: Date) {
        (self.home, self.config, self.now) = (home, config, now)
        memory = FileManager.default.contents(atPath: Self.path(home, config.name)).flatMap { try? JSON.decoder().decode(Memory.self, from: $0) } ?? Memory()
        before = memory
    }

    private static func path(_ home: Home, _ name: String) -> String { home.folder(name) + "/reminders.json" }

    /// Not being able to write it down only means that the user hears it again.
    func save() {
        guard memory != before, let data = try? JSON.encoder().encode(memory) else { return }
        try? Disk.writeAtomically(data, to: Self.path(home, config.name))
    }

    private mutating func say(_ kind: Notice.Kind, _ title: String, _ message: String, about computer: Int64? = nil) {
        notices.append(Notice(kind: kind, backup: config.name, computer: computer, title: title, message: message))
    }

    /// How long ago that was. When the clock was ahead then, it doesn't count.
    private func passed(since date: Date?) -> TimeInterval {
        guard let date, date <= now + Activity.clockMargin else { return .infinity }
        return now.timeIntervalSince(date)
    }

    /// What is wrong with the settings, or nil. Nothing is backed up until that is solved, so it comes once a day.
    mutating func settings(_ error: String?) {
        guard let error else {
            if memory.settings != nil { solved.append(Notice.id(.settings, config.name)) }
            memory.settings = nil
            return
        }
        guard passed(since: memory.settings) >= Self.day else { return }
        memory.settings = now
        say(.settings, "The settings of “\(config.name)” can't be read", "It isn't backed up until that is solved. \(error)")
    }

    /// Trying again didn't help. The same failure is news once a day.
    mutating func failed(_ error: String) {
        guard memory.failure != error || passed(since: memory.said) >= Self.day else { return }
        (memory.failure, memory.said) = (error, now)
        say(.failed, "“\(config.name)” wasn't backed up", error)
    }

    /// `known` are the warnings of earlier backups. At most once a day: a program can keep making files
    /// that only it can read. What is new in the meantime is said the next time.
    mutating func done(_ warnings: [String], known: Set<String>) {
        var seen = known.subtracting(memory.unsaid ?? [])
        let new = warnings.prefix(Activity.mostWarnings).filter { !$0.hasSuffix(Backup.readsAgain) && !$0.hasPrefix(Repository.notCopied) && seen.insert($0).inserted }
        guard let first = new.first else { return }
        let rest = (memory.unsaid ?? []).filter { !new.contains($0) }
        // Not a full day, or a daily backup would now and then come just too early.
        guard passed(since: memory.warned) >= Self.day - 3600 else {
            memory.unsaid = (rest + new).suffix(Activity.mostWarnings)
            return
        }
        (memory.warned, memory.unsaid) = (now, rest.isEmpty ? nil : rest)
        say(.warnings, "“\(config.name)” was backed up, but not everything", first + (new.count > 1 ? "\nAnd \((new.count - 1).formatted()) more. See the Log." : ""))
    }

    /// `known` are the problems of earlier cleanups. A damaged file is found again every time.
    /// `hadProblems` is about the last one.
    mutating func cleanedUp(_ problems: [String], known: Set<String>, hadProblems: Bool) {
        if problems.isEmpty && hadProblems { solved.append(Notice.id(.cleanup, config.name)) }
        let new = problems.filter { !known.contains($0) }
        guard let first = new.first else { return }
        say(.cleanup, "“\(config.name)” was cleaned up, but with problems", first + (new.count > 1 ? "\nAnd \((new.count - 1).formatted()) more. See the Log." : ""))
    }

    /// It stopped trying, until the next time that a cleanup is due.
    mutating func notCleanedUp(_ error: String) { say(.cleanup, "“\(config.name)” wasn't cleaned up", error) }

    /// Once a day until there is a backup.
    mutating func look(_ log: [Activity], _ reason: Reason) {
        // Files that didn't fit on this Mac aren't backed up at all. The last line is right, also with a wrong clock.
        let latest = log.last { $0.error == nil }, left = latest?.offline == true ? latest?.waitingFiles : nil
        if latest?.offline != true, memory.full != nil {
            memory.full = nil
            solved.append(Notice.id(.room, config.name))
        } else if let latest, let left, memory.full == nil, passed(since: memory.room) >= 7 * Self.day {
            // Not at every absence: a laptop can be away every day.
            (memory.full, memory.room) = (true, now)
            say(.room, "“\(config.name)” doesn't fit on this Mac", "\(left == 1 ? "1 file isn't" : "\(left.formatted()) files aren't") backed up until the drive is back, because \(latest.whyNoRoom(config)).")
        }
        let last = home.lastOnTheDrive(config.name, log, now)
        guard let days = config.daysLate(since: last, now) else {
            memory.late = nil
            if memory.said != nil, let latest = log.last(where: { $0.cause == nil }), latest.error == nil {
                (memory.said, memory.failure) = (nil, nil)
                solved += [Notice.id(.failed, config.name), Notice.id(.overdue, config.name)]
            }
            return
        }
        if passed(since: memory.late) == .infinity { memory.late = now }
        guard passed(since: memory.late) >= Self.grace, passed(since: memory.said) >= Self.day else { return }
        memory.said = now
        let time = days == 1 ? "1 day" : "\(days) days"
        if case .away(_, waiting: true) = reason {
            var but = ""
            if let latest, let left { but = ", except \(left == 1 ? "1 file that isn't" : "\(left.formatted()) files that aren't") backed up at all, because \(latest.whyNoRoom(config))" }
            return say(.overdue, "“\(config.name)” is waiting for its drive", "The drive hasn't been there for \(time). Everything new is only on this Mac until then\(but).")
        }
        let never = !log.contains { $0.error == nil }
        say(.overdue, never ? "“\(config.name)” hasn't been backed up from this Mac yet" : "“\(config.name)” hasn't been backed up for \(time)", explain(reason, log))
    }

    private func explain(_ reason: Reason, _ log: [Activity]) -> String {
        switch reason {
        case .away(let text, _), .because(let text): return text
        case .unknown: break
        }
        if let latest = log.last, let error = latest.error {
            return latest.cancelled ? "The last backup was stopped before it was done." : error
        }
        return config.schedule == nil ? "It has no schedule, so it only runs when you start it." : "Open TurnBackTime to see what it is doing."
    }

    /// The other computers in this backup. This Mac only knows what they did until its own last backup on
    /// the drive, so that is when they are judged. By today's date, it would say that they are late when
    /// this Mac is. `others` is only asked for after a new one.
    mutating func look(at others: () throws -> [(computer: Computer, last: Date, isComplete: Bool)], asOf time: Date) {
        guard memory.seen != time, let others = try? others() else { return }
        memory.seen = time
        var said = memory.others ?? [:]
        for (c, last, isComplete) in others {
            let key = String(c.id)
            guard config.watchOthers, let days = c.daysLate(since: last, time) else {
                if said.removeValue(forKey: key) != nil { solved.append(Notice.id(.other, config.name, c.id)) }
                continue
            }
            guard passed(since: said[key]) >= Double(Computer.patience) * Self.day else { continue }
            said[key] = now
            say(.other, isComplete ? "“\(c.name)” hasn't been backed up for \(days) days" : "“\(c.name)” hasn't finished its first backup in \(days) days",
                "This Mac saw that at its own last backup. Both use “\(config.name)”. Open TurnBackTime there to see why.", about: c.id)
        }
        memory.others = said.isEmpty ? nil : said
    }
}

extension Repository {
    /// The other computers in this backup and their last complete backup, as far as this Mac knows. For
    /// one that never finished any, `last` is when it began the first.
    public func othersLastRun() throws -> [(computer: Computer, last: Date, isComplete: Bool)] {
        try others().compactMap { c in
            let runs = try catalog.runs(where: "computer=?", [.int(c.id)])
            if let last = runs.last(where: \.complete) { return (c, last.finished, true) }
            return runs.first.map { (c, $0.started, false) }
        }
    }
}
