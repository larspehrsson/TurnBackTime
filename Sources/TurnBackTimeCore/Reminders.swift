import Foundation

/// Something about a backup that the user should hear about.
public struct Notice: Equatable {
    public enum Kind: String { case failed, overdue, warnings, other, cleanup }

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

    public func daysLate(since last: Date, _ now: Date = Date()) -> Int? { config.daysLate(since: last, now, limit: Self.patience) }
}

extension Home {
    /// When everything was last on the drive, by the log. If that never happened: when the backup was set up.
    public func lastOnTheDrive(_ name: String, _ log: [Activity]? = nil) -> Date {
        let done = (log ?? activities(name)).filter { $0.error == nil && $0.offline != true }
        if let last = done.map(\.finished).max() { return last }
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
    }

    private static let day = 86400.0
    /// A Mac that was off for a week first gets the chance to connect, and to make its backup.
    static let grace = 3600.0

    private let home: Home
    private let config: BackupConfig
    private let now: Date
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

    /// It stopped trying. The same failure is news once a day.
    mutating func failed(_ error: String) {
        guard memory.failure != error || now.timeIntervalSince(memory.said ?? .distantPast) >= Self.day else { return }
        (memory.failure, memory.said) = (error, now)
        say(.failed, "“\(config.name)” wasn't backed up", error)
    }

    /// `known` are the warnings of earlier backups.
    mutating func done(_ warnings: [String], known: Set<String>) {
        var seen = known
        let new = warnings.prefix(Activity.mostWarnings).filter { !$0.hasSuffix(Backup.readsAgain) && !$0.hasPrefix(Repository.notCopied) && seen.insert($0).inserted }
        guard let first = new.first else { return }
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
        let last = home.lastOnTheDrive(config.name, log)
        guard let days = config.daysLate(since: last, now) else {
            memory.late = nil
            if memory.said != nil, let latest = log.last(where: { $0.cause == nil }), latest.error == nil {
                (memory.said, memory.failure) = (nil, nil)
                solved += [Notice.id(.failed, config.name), Notice.id(.overdue, config.name)]
            }
            return
        }
        memory.late = memory.late ?? now
        guard now.timeIntervalSince(memory.late!) >= Self.grace, now.timeIntervalSince(memory.said ?? .distantPast) >= Self.day else { return }
        memory.said = now
        let time = days == 1 ? "1 day" : "\(days) days"
        if case .away(_, waiting: true) = reason {
            return say(.overdue, "“\(config.name)” is waiting for its drive", "The drive hasn't been there for \(time). Everything new is only on this Mac until then.")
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

    /// The other computers in this backup. Only right after a backup, when this Mac knows what they did.
    mutating func look(at others: [(computer: Computer, last: Date)]) {
        var said = memory.others ?? [:]
        for (c, last) in others {
            let key = String(c.id)
            guard config.watchOthers, let days = c.daysLate(since: last, now) else {
                if said.removeValue(forKey: key) != nil { solved.append(Notice.id(.other, config.name, c.id)) }
                continue
            }
            guard now.timeIntervalSince(said[key] ?? .distantPast) >= Double(Computer.patience) * Self.day else { continue }
            said[key] = now
            say(.other, "“\(c.name)” hasn't been backed up for \(days) days", "It uses the backup “\(config.name)” together with this Mac. Open TurnBackTime there to see why.", about: c.id)
        }
        memory.others = said.isEmpty ? nil : said
    }
}

extension Repository {
    /// The other computers in this backup and their last complete backup, as far as this Mac knows.
    public func othersLastRun() throws -> [(computer: Computer, last: Date)] {
        try others().compactMap { c in
            try catalog.runs(where: "computer=? AND complete=1", [.int(c.id)]).last.map { (c, $0.finished) }
        }
    }
}
