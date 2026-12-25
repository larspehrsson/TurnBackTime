import Foundation
import IOKit.ps

/// When a backup or a cleanup runs by itself.
public struct Schedule: Codable, Equatable {
    public enum Kind: String, Codable, CaseIterable { case hours, daily, twiceDaily, weekly, monthly }

    public var kind = Kind.hours
    /// For `hours`: every so many hours.
    public var hours = 4
    /// For `hours`: one of the times, in minutes after midnight, so that several computers don't all
    /// start at once. Nil is midnight, as in settings from before this could be set.
    public var start: Int?
    /// Minutes after midnight. The second one is for `twiceDaily`.
    public var time = 12 * 60
    public var secondTime = 18 * 60
    /// 1 is Sunday, as in Calendar.
    public var weekdays: Set<Int> = [2]
    /// In a shorter month, the last day.
    public var monthDay = 1
    public var onlyOnPower = false
    /// How often to try again after a failure, and how long to wait first.
    public var retries = 5
    public var retryMinutes = 5
    /// When it was set. Times before that don't count as missed.
    public var since = Date()

    public init() {}

    func validate() throws {
        guard (1...24).contains(hours), (0..<1440).contains(time), (0..<1440).contains(secondTime), (0..<1440).contains(start ?? 0), (1...31).contains(monthDay),
            weekdays.allSatisfy((1...7).contains), retries >= 0, retryMinutes >= 1 else { throw BackupError("The schedule isn't valid") }
        guard kind != .weekly || !weekdays.isEmpty else { throw BackupError("Choose at least one day of the week") }
    }

    /// For `hours`: the first time of the day.
    public var firstTime: Int { (start ?? 0) % (hours * 60) }

    private func times(on day: Date, _ calendar: Calendar) -> [Date] {
        var minutes: [Int]
        switch kind {
        case .hours: minutes = Array(stride(from: firstTime, to: 1440, by: hours * 60))
        case .daily: minutes = [time]
        case .twiceDaily: minutes = [time, secondTime]
        case .weekly: minutes = weekdays.contains(calendar.component(.weekday, from: day)) ? [time] : []
        case .monthly:
            let last = calendar.range(of: .day, in: .month, for: day)?.count ?? 31
            minutes = calendar.component(.day, from: day) == min(monthDay, last) ? [time] : []
        }
        // By the clock and not by adding seconds, so that summer time doesn't move them.
        return minutes.compactMap { calendar.date(bySettingHour: $0 / 60, minute: $0 % 60, second: 0, of: day) }
    }

    /// The last time it should have run.
    public func latest(before now: Date, calendar: Calendar = .current) -> Date? {
        for back in 0...62 {
            guard let day = calendar.date(byAdding: .day, value: -back, to: calendar.startOfDay(for: now)) else { continue }
            if let t = times(on: day, calendar).filter({ $0 <= now }).max() { return t }
        }
        return nil
    }

    public func next(after now: Date, calendar: Calendar = .current) -> Date? {
        for ahead in 0...62 {
            guard let day = calendar.date(byAdding: .day, value: ahead, to: calendar.startOfDay(for: now)) else { continue }
            if let t = times(on: day, calendar).filter({ $0 > now }).min() { return t }
        }
        return nil
    }

    /// Whether to start now. This looks back instead of waiting for an exact moment, so a time
    /// at which the Mac was asleep or off is made up for. A backup to this Mac is enough while
    /// the drive is away. When it is back, that still has to be copied, see `shouldCopy`.
    func isDue(_ now: Date, attempts: [Activity], waiting: Bool = false, away: Bool = false, calendar: Calendar = .current) -> Bool {
        if !away, shouldCopy(now, attempts: attempts, waiting: waiting) { return true }
        guard let slot = latest(before: now, calendar: calendar), slot >= since else { return false }
        let tried = attempts.filter { $0.finished >= slot && !$0.isAhead(of: now) && $0.cause != .interrupted }
        if tried.contains(where: { $0.error == nil || $0.cancelled }) { return false }
        let failures = tried.filter(\.isFailure)
        return failures.count <= retries && hasWaited(now, after: failures)
    }

    /// Whether to copy what was backed up without the drive. Until then it is only here, so this never
    /// stops for good. `waiting` says that there is something, also when that backup was stopped or
    /// failed halfway.
    func shouldCopy(_ now: Date, attempts: [Activity], waiting: Bool = false) -> Bool {
        let attempts = attempts.filter { !$0.isAhead(of: now) }
        let done = attempts.lastIndex { $0.error == nil }
        guard waiting || done.map({ attempts[$0].offline == true }) ?? false else { return false }
        // The user doesn't want it now. After the next attempt, on a schedule or by hand, that is over.
        let stop = attempts.lastIndex(where: \.isStopped)
        if let stop, stop == attempts.count - 1 { return false }
        return hasWaited(now, after: attempts[(max(done ?? -1, stop ?? -1) + 1)...].filter(\.isFailure))
    }

    /// Whether to tell about the last failure. Only after all the retries: one that goes away by itself is
    /// no news. The next scheduled time can come before the last retry, so what counts is how often it
    /// failed since the last success.
    func isNews(_ now: Date, attempts: [Activity]) -> Bool {
        let attempts = attempts.filter { !$0.isAhead(of: now) }
        let last = attempts.lastIndex { $0.error == nil || $0.isStopped } ?? -1
        let count = attempts[(last + 1)...].filter(\.isFailure).count
        return count > 0 && count % (retries + 1) == 0
    }

    /// After the last retry, the wait gets longer every time, up to a day.
    private func hasWaited(_ now: Date, after failures: [Activity]) -> Bool {
        guard let last = failures.map(\.finished).max() else { return true }
        let wait = Double(retryMinutes) * 60, more = pow(2, Double(max(0, failures.count - retries)))
        return now >= last + max(wait, min(86400, wait * more))
    }
}

/// Runs what is due. macOS starts this every five minutes; most of the time there is nothing to do.
public enum Scheduler {
    /// Whether the app should finish this backup as soon as the drive is back, because it was made
    /// without the drive and has no schedule. With one, `run` does that.
    public static func isLeftToTheApp(_ config: BackupConfig, home: Home, now: Date = Date()) -> Bool {
        guard config.schedule == nil, home.running(config.name) == nil else { return false }
        // There is no next time that starts it again after the user stopped it. So it does that after a day.
        let attempts = home.activities(config.name).filter { !$0.isStopped || $0.finished > now - 86400 }
        return Schedule().shouldCopy(now, attempts: attempts, waiting: Repository.isWaiting(config, home))
    }

    /// `cancelled` tells whether to stop, and why. `outdated` tells that the app was replaced by an
    /// update since this process started. macOS then no longer gives it the keys, so the next backup
    /// is left to the new version, which starts within five minutes. One that runs already has them.
    /// Returns what the user should hear about. `solved` gets the ids of what isn't true any more.
    public static func run(home: Home = Home(), now: () -> Date = Date.init, onBattery: Bool = isOnBattery, outdated: () -> Bool = { false },
                           cancelled: @escaping () -> Activity.Cause? = { nil }, solved: ([String]) -> Void = { _ in }) -> [Notice] {
        var notices: [Notice] = []
        for name in home.names() {
            guard cancelled() == nil, !outdated() else { break }
            guard home.running(name) == nil else { continue }
            let config: BackupConfig
            do { config = try home.load(name) } catch {
                guard Disk.exists(home.configPath(name)) else { continue }  // removed just now
                var reminders = Reminders(home, BackupConfig(name: name, destination: "", sources: []), now: now())
                reminders.settings("\(error)")
                reminders.save()
                notices += reminders.notices
                continue
            }
            var reminders = Reminders(home, config, now: now()), reason = Reminders.Reason.unknown
            reminders.settings(nil)
            if let schedule = config.schedule {
                if schedule.onlyOnPower && onBattery {
                    reason = .because("It doesn't start on battery power, and this Mac isn't connected to power.")
                } else {
                    reason = attempt(config, schedule, home, now, cancelled, &reminders)
                    reminders.now = now()  // a backup can take hours
                }
            }
            if cancelled() == nil {
                let log = home.activities(name)
                reminders.look(log, reason)
                if let last = Home.lastOnTheDrive(in: log, now()) { reminders.look(at: { try Repository(config, home: home).othersLastRun() }, asOf: last) }
            }
            if cancelled() == nil, !outdated() { cleanUp(config, home, now, onBattery, cancelled, &reminders) }
            reminders.save()
            notices += reminders.notices
            if !reminders.solved.isEmpty { solved(reminders.solved) }
        }
        return notices
    }

    /// Makes a backup if one is due. Returns why not, when that is news for this process.
    private static func attempt(_ config: BackupConfig, _ schedule: Schedule, _ home: Home, _ now: () -> Date, _ cancelled: @escaping () -> Activity.Cause?,
                                _ reminders: inout Reminders) -> Reminders.Reason {
        let name = config.name, all = home.activities(name).filter { !$0.isAhead(of: now()) }
        guard schedule.isDue(now(), attempts: all, waiting: Repository.isWaiting(config, home)) else { return .unknown }
        var reason = Reminders.Reason.unknown
        do {
            let repo = try Repository(config, home: home)
            let away = repo.unreachable()
            if let away {
                // Away from home, or the drive is off. Tried again every time.
                let canWait = try repo.canWorkOffline()
                reason = .away("\(away)", waiting: canWait)
                guard schedule.isDue(now(), attempts: all, away: true) else { return reason }
                guard canWait else {
                    let slot = schedule.latest(before: now()) ?? .distantPast
                    if !all.contains(where: { $0.cause == .unreachable && $0.finished >= slot }) {
                        var a = Activity(started: now(), finished: now())
                        a.error = "\(away)"
                        a.cause = .unreachable
                        home.add(a, to: name)
                    }
                    return reason
                }
            }
            let report = try Backup.run(repo, cancelled: { cancelled() != nil }, cause: cancelled, away: away)
            let lately = all.filter { $0.finished > now() - 30 * 86400 }
            reminders.done(report.warnings, known: Set(lately.flatMap(\.warnings)))
        } catch {
            if error is Repository.Busy || error is Repository.BusyHere { return .because("\(error)") }  // tried again every time
            if error is Cancelled { return reason }
            let log = home.activities(name)
            // The drive went away halfway. Tried again every time.
            if log.last?.cause == .unreachable { return .because("\(error)") }
            if schedule.isNews(now(), attempts: log) { reminders.failed("\(error)") }
        }
        return reason
    }

    /// Cleans up if that is due. While backups fail, or only reach this Mac, nothing old is deleted:
    /// it may be all there is. The first complete backup on the drive is followed by the cleanup.
    private static func cleanUp(_ config: BackupConfig, _ home: Home, _ now: () -> Date, _ onBattery: Bool, _ cancelled: @escaping () -> Activity.Cause?,
                                _ reminders: inout Reminders) {
        let name = config.name, before = home.cleanups(name)
        guard let schedule = config.cleanupSchedule, !(schedule.onlyOnPower && onBattery), schedule.isDue(now(), attempts: before),
            let last = home.activities(name).last, last.error == nil, last.offline != true else { return }
        do {
            let repo = try Repository(config, home: home)
            guard repo.unreachable() == nil else { return }  // tried again every time
            let report = try repo.cleanup(now: now(), cancelled: { cancelled() != nil }, cause: cancelled)
            reminders.cleanedUp(report.problems, known: Set(before.filter { $0.finished > now() - 60 * 86400 }.flatMap(\.warnings)),
                                hadProblems: before.last { !$0.cancelled }.map { $0.error != nil || !$0.warnings.isEmpty } ?? false)
        } catch {
            if error is Repository.Busy || error is Repository.BusyHere || error is Cancelled { return }
            let slot = schedule.latest(before: now()) ?? .distantPast
            let count = home.cleanups(name).filter { $0.finished >= slot && !$0.isAhead(of: now()) && $0.error != nil && $0.cause == nil }.count
            if count > schedule.retries { reminders.notCleanedUp("\(error)") }
        }
    }

    public static var isOnBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return false }
        return IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? == kIOPMBatteryPowerKey
    }
}

/// A backup or cleanup that is running, written down so that the app can show what a scheduled one does.
public struct Running: Codable {
    public var process: Int32
    public var started: Date
    public var filesSeen = 0
    public var bytesRead: Int64 = 0
    public var bytesStored: Int64 = 0
    public var offline = false
    public var copied: Int64 = 0
    public var toCopy: Int64 = 0
    /// See `BackupReport`. Nil from a version that didn't say.
    public var current: String?
    public var recent: [Change]?
    /// Whether it is a cleanup.
    public var cleaning: Bool?

    /// Whether another process of ours is really still there. After a crash, its number may be
    /// somebody else's by now.
    var isAlive: Bool {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(process, &path, UInt32(path.count)) > 0 else { return false }
        let name = (String(cString: path) as NSString).lastPathComponent.lowercased()
        guard name.hasPrefix("turnback") || process == getpid() else { return false }
        // It can also be the app, or another command. That started later than this backup.
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, size) == size else { return true }
        return Double(info.pbi_start_tvsec) < started.timeIntervalSince1970 + 60
    }

    /// Asks it to stop, as the user would.
    public func stop() { if isAlive && process != getpid() { kill(process, SIGINT) } }
}

extension Home {
    private func runningPath(_ name: String) -> String { folder(name) + "/running.json" }

    /// The backup or cleanup that is running now, in whatever process.
    public func running(_ name: String) -> Running? {
        guard let data = FileManager.default.contents(atPath: runningPath(name)), let r = try? JSON.decoder().decode(Running.self, from: data) else { return nil }
        return r.isAlive ? r : nil
    }

    /// Only for showing, so problems with it are ignored.
    func setRunning(_ running: Running?, _ name: String) {
        guard let running else { unlink(runningPath(name)); return }
        let temp = runningPath(name) + ".tmp"
        guard let data = try? JSON.encoder().encode(running), FileManager.default.createFile(atPath: temp, contents: data) else { return }
        rename(temp, runningPath(name))
    }
}
