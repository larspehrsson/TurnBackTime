import XCTest
@testable import TurnBackTimeCore

final class ScheduleTests: XCTestCase {
    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Copenhagen")!
        return c
    }()

    private func at(_ text: String) -> Date {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: text)!
    }

    func testTimes() {
        func check(_ now: String, _ latest: String, _ next: String, line: UInt = #line, _ change: (inout Schedule) -> Void) {
            var s = Schedule()
            change(&s)
            XCTAssertEqual(s.latest(before: at(now), calendar: calendar), at(latest), line: line)
            XCTAssertEqual(s.next(after: at(now), calendar: calendar), at(next), line: line)
        }
        check("2026-12-23 15:30", "2026-12-23 12:00", "2026-12-23 16:00") { $0.kind = .hours }
        check("2026-12-23 23:30", "2026-12-23 20:00", "2026-12-24 00:00") { $0.kind = .hours }
        // From any of its times, all around the clock.
        for start in [90, 330, 1290] { check("2026-12-23 15:30", "2026-12-23 13:30", "2026-12-23 17:30") { $0.start = start } }
        check("2026-12-23 23:30", "2026-12-23 21:30", "2026-12-24 01:30") { $0.start = 1290 }
        check("2026-12-23 01:29", "2026-12-22 21:30", "2026-12-23 01:30") { $0.start = 1290 }
        check("2026-12-23 15:10", "2026-12-23 14:15", "2026-12-23 15:15") { $0.hours = 1; $0.start = 555 }
        check("2026-12-23 11:59", "2026-12-22 12:00", "2026-12-23 12:00") { $0.kind = .daily }
        check("2026-12-23 12:00", "2026-12-23 12:00", "2026-12-24 12:00") { $0.kind = .daily }
        check("2026-12-23 12:30", "2026-12-23 12:00", "2026-12-23 18:00") { $0.kind = .twiceDaily }
        // The 23rd is a Wednesday.
        check("2026-12-23 12:30", "2026-12-21 12:00", "2026-12-25 12:00") { $0.kind = .weekly; $0.weekdays = [2, 6] }
        check("2026-12-23 11:00", "2026-12-16 12:00", "2026-12-23 12:00") { $0.kind = .weekly; $0.weekdays = [4] }
        check("2027-02-10 11:00", "2027-01-31 12:00", "2027-02-28 12:00") { $0.kind = .monthly; $0.monthDay = 31 }
        // The clock goes from 02:00 to 03:00 on 28 March, and noon stays noon.
        check("2027-03-28 11:00", "2027-03-27 12:00", "2027-03-28 12:00") { $0.kind = .daily }
        check("2027-03-28 03:10", "2027-03-28 03:00", "2027-03-29 02:30") { $0.kind = .daily; $0.time = 150 }
    }

    /// Settings from before the start could be set.
    func testOldSettings() throws {
        var s = Schedule()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
        XCTAssertNil(json["start"])
        XCTAssertEqual(try JSONDecoder().decode(Schedule.self, from: JSONSerialization.data(withJSONObject: json)).firstTime, 0)
        json["start"] = 615
        XCTAssertEqual(try JSONDecoder().decode(Schedule.self, from: JSONSerialization.data(withJSONObject: json)).firstTime, 135)
        s.start = 1440
        XCTAssertThrowsError(try s.validate())
        s.start = 1439
        XCTAssertNoThrow(try s.validate())
    }

    func testDue() {
        var s = Schedule()
        s.kind = .daily
        s.since = at("2026-12-20 09:00")
        func attempt(_ start: String, _ end: String, _ error: String? = nil, _ cause: Activity.Cause? = nil) -> Activity {
            var a = Activity(started: at(start), finished: at(end))
            a.error = error
            a.cause = cause
            a.cancelled = cause == .stopped || cause == .interrupted
            return a
        }
        func due(_ now: String, _ attempts: Activity...) -> Bool { s.isDue(at(now), attempts: attempts, calendar: calendar) }
        XCTAssertFalse(due("2026-12-20 11:59"), "times before it was set weren't missed")
        XCTAssertTrue(due("2026-12-20 12:01"))
        XCTAssertTrue(due("2026-12-22 08:00"), "made up for after the Mac was off")
        XCTAssertFalse(due("2026-12-21 08:00", attempt("2026-12-20 12:01", "2026-12-20 12:05")))
        XCTAssertTrue(due("2026-12-21 12:00", attempt("2026-12-20 12:01", "2026-12-20 12:05")))
        XCTAssertFalse(due("2026-12-21 15:00", attempt("2026-12-21 08:00", "2026-12-21 14:00")), "a long one that ended after noon")
        XCTAssertFalse(due("2026-12-20 12:10", attempt("2026-12-20 12:01", "2026-12-20 12:05", "Stopped", .stopped)), "the user stopped it")
        XCTAssertTrue(due("2026-12-20 12:10", attempt("2026-12-20 12:01", "2026-12-20 12:09", "Stopped", .interrupted)), "a shutdown stopped it")
        XCTAssertFalse(due("2026-12-20 12:08", attempt("2026-12-20 12:01", "2026-12-20 12:05", "x")), "not yet")
        XCTAssertTrue(due("2026-12-20 12:10", attempt("2026-12-20 12:01", "2026-12-20 12:05", "x")))
        s.retries = 1
        let failed = attempt("2026-12-20 12:01", "2026-12-20 12:05", "x")
        XCTAssertFalse(due("2026-12-20 13:00", failed, failed))
        XCTAssertTrue(due("2026-12-21 12:00", failed, failed), "a new day")
        let away = attempt("2026-12-20 12:01", "2026-12-20 12:01", "x", .unreachable)
        XCTAssertTrue(due("2026-12-20 12:02", away, away, away), "never gives up on a drive that isn't there")

        var here = attempt("2026-12-20 12:01", "2026-12-20 12:05")
        here.offline = true
        XCTAssertTrue(due("2026-12-20 12:10", here), "to be copied when the drive is back")
        XCTAssertFalse(s.isDue(at("2026-12-20 12:10"), attempts: [here], away: true, calendar: calendar))
        XCTAssertTrue(s.isDue(at("2026-12-21 12:10"), attempts: [here], away: true, calendar: calendar))
        XCTAssertFalse(due("2026-12-20 12:20", here, attempt("2026-12-20 12:10", "2026-12-20 12:12")))
        // Copying it never stops for good. After the last retry, the wait gets longer, up to a day.
        s.retries = 2
        func copies(_ now: Date, _ failures: Int) -> Bool {
            s.shouldCopy(now, attempts: [here] + Array(repeating: attempt("2026-12-20 12:10", "2026-12-20 12:12", "x"), count: failures))
        }
        for (failures, minutes) in [(1, 5), (2, 5), (3, 10), (4, 20), (5, 40), (8, 320), (11, 1440), (500, 1440)] {
            let time = at("2026-12-20 12:12") + Double(minutes) * 60
            XCTAssertFalse(copies(time - 1, failures), "\(failures)")
            XCTAssertTrue(copies(time, failures), "\(failures)")
        }
        s.retries = 1
        let stopped = attempt("2026-12-20 12:10", "2026-12-20 12:12", "Stopped", .stopped)
        XCTAssertFalse(due("2026-12-20 12:20", here, stopped))
        XCTAssertTrue(due("2026-12-21 12:00", here, stopped), "stopped for today, not for ever")
    }

    /// One backup was made while the clock was a year ahead.
    func testClockWasAhead() throws {
        var s = Schedule()
        s.since = at("2026-12-20 09:00")
        func attempt(_ time: String, offline: Bool = false, _ error: String? = nil) -> Activity {
            var a = Activity(started: at(time), finished: at(time))
            (a.error, a.offline) = (error, offline ? true : nil)
            return a
        }
        func due(_ now: String, _ attempts: Activity...) -> Bool { s.isDue(at(now), attempts: attempts, calendar: calendar) }
        let ahead = attempt("2027-12-22 12:00"), before = attempt("2026-12-22 08:00")
        XCTAssertTrue(due("2026-12-22 12:10", before, ahead))
        XCTAssertFalse(due("2026-12-22 12:30", before, ahead, attempt("2026-12-22 12:15")))
        XCTAssertTrue(due("2026-12-22 16:00", before, ahead, attempt("2026-12-22 12:15")), "and it goes on")
        XCTAssertFalse(due("2026-12-22 12:10", attempt("2026-12-22 12:12")), "a few minutes are no mistake")
        XCTAssertTrue(due("2026-12-22 12:10", attempt("2026-12-22 12:05", offline: true), ahead), "still to be copied")

        let sandbox = try Sandbox()
        try sandbox.write("a", "a")
        try scheduled(sandbox)
        _ = try sandbox.create()
        sandbox.home.add(Activity(started: Date() + 365 * 86400, finished: Date() + 365 * 86400), to: "Test")
        _ = Scheduler.run(home: sandbox.home, onBattery: false)
        XCTAssertEqual(try sandbox.open().completeRuns().count, 1)
    }

    /// Every day, last due a minute ago, so that a test never runs across the next time.
    private func daily(_ s: Sandbox, _ change: (inout Schedule) -> Void = { _ in }) throws {
        let now = Calendar.current.dateComponents([.hour, .minute], from: Date() - 60)
        try scheduled(s) {
            $0.kind = .daily
            $0.time = now.hour! * 60 + now.minute!
            change(&$0)
        }
    }

    private func scheduled(_ s: Sandbox, _ change: (inout Schedule) -> Void = { _ in }) throws {
        var schedule = Schedule()
        schedule.kind = .hours
        schedule.hours = 1
        schedule.since = Date() - 86400
        change(&schedule)
        s.config.schedule = schedule
    }

    func testRunning() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        try scheduled(s)
        _ = try s.create()
        XCTAssertEqual(Scheduler.run(home: s.home, onBattery: false).count, 0)
        XCTAssertEqual(try s.open().completeRuns().count, 1)
        XCTAssertNil(s.home.running("Test"))
        _ = Scheduler.run(home: s.home, onBattery: false)
        XCTAssertEqual(try s.open().completeRuns().count, 1, "once an hour is enough")
        _ = Scheduler.run(home: s.home, now: { Date() + 3600 }, onBattery: false)
        XCTAssertEqual(try s.open().completeRuns().count, 2)

        try scheduled(s) { $0.onlyOnPower = true }
        try s.home.save(s.config)
        _ = Scheduler.run(home: s.home, now: { Date() + 7200 }, onBattery: true)
        XCTAssertEqual(try s.open().completeRuns().count, 2)
        s.config.schedule = nil
        try s.home.save(s.config)
        _ = Scheduler.run(home: s.home, now: { Date() + 7200 }, onBattery: false)
        XCTAssertEqual(try s.open().completeRuns().count, 2)
    }

    /// An update replaced the app while this process was running.
    func testLeavesTheRestToANewVersion() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        try scheduled(s)
        _ = try s.create()
        XCTAssertEqual(Scheduler.run(home: s.home, onBattery: false, outdated: { true }).count, 0)
        XCTAssertEqual(s.home.activities("Test").count, 0, "not even a failure")
        _ = Scheduler.run(home: s.home, onBattery: false)
        XCTAssertEqual(try s.open().completeRuns().count, 1)
    }

    func testDriveAway() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        try scheduled(s)
        _ = try s.create()
        rename(s.share, s.root + "/away")
        for _ in 0..<3 { XCTAssertEqual(Scheduler.run(home: s.home, onBattery: false).count, 0, "no news yet") }
        XCTAssertEqual(s.home.activities("Test").map(\.cause), [.unreachable], "logged once")
        func run(_ hours: Double) -> [Notice] { Scheduler.run(home: s.home, now: { Date() + 4 * 86400 + hours * 3600 }, onBattery: false) }
        XCTAssertEqual(run(0), [], "the Mac may just have been off")
        let late = run(1.1)
        XCTAssertEqual(late.map(\.title), ["“Test” hasn't been backed up from this Mac yet"])
        XCTAssertTrue(late[0].message.contains(s.destination), late[0].message)
        XCTAssertEqual(run(2), [], "said today already")
        XCTAssertEqual(run(26).map(\.id), ["Test/overdue"], "every day")
        rename(s.root + "/away", s.share)
        _ = Scheduler.run(home: s.home, now: { Date() + 4 * 86400 }, onBattery: false)
        XCTAssertEqual(try s.open().completeRuns().count, 1, "runs as soon as the drive is back")
    }

    /// The app finishes these while it is open, also without a schedule.
    func testWaitingWithoutASchedule() throws {
        let s = try Sandbox()
        try s.write("a", "1")
        _ = try s.create()
        func needed(_ hours: Double = 0) throws -> Bool {
            Scheduler.isLeftToTheApp(try s.home.load("Test"), home: s.home, now: Date() + hours * 3600)
        }
        XCTAssertFalse(try needed(), "nothing backed up yet")
        _ = try s.backup()
        XCTAssertFalse(try needed())
        s.unplug()
        try s.write("a", "2")
        XCTAssertTrue(try s.backup().offline)
        XCTAssertTrue(try needed())

        var failed = Activity(started: Date(), finished: Date())
        failed.error = "Something else"
        s.home.add(failed, to: "Test")
        XCTAssertFalse(try needed(), "not again and again")
        XCTAssertTrue(try needed(0.1))
        s.plugIn()
        XCTAssertFalse(try s.backup().offline)
        XCTAssertFalse(try needed(0.1))

        s.unplug()
        XCTAssertTrue(try s.backup().offline)
        var stopped = Activity(started: Date(), finished: Date())
        (stopped.error, stopped.cancelled, stopped.cause) = ("Stopped", true, .stopped)
        s.home.add(stopped, to: "Test")
        XCTAssertFalse(try needed(1), "the user stopped it")
        XCTAssertTrue(try s.backup().offline)
        XCTAssertTrue(try needed())
        var config = try s.home.load("Test")
        config.schedule = Schedule()
        try s.home.save(config)
        XCTAssertFalse(try needed(), "the schedule does it")
    }

    /// Without the drive, and stopped, failed or crashed after part of it was kept on this Mac.
    func testHalfABackupWithoutTheDrive() throws {
        for how in ["stopped", "interrupted", "failed", "crashed"] {
            let s = try Sandbox()
            try s.write("a", "1")
            _ = try s.create()
            try s.backup()
            func needed(_ hours: Double = 0) throws -> Bool { Scheduler.isLeftToTheApp(try s.home.load("Test"), home: s.home, now: Date() + hours * 3600) }

            s.unplug()
            try s.write("a", "2")
            for i in 0..<30 { try s.write("d\(i + 10)/new", random(3_000_000)) }
            let repo = try s.open(), log = s.home.folder("Test") + "/activity.jsonl", before = try Data(contentsOf: URL(fileURLWithPath: log))
            repo.commitBytes = 10_000_000
            let fails = ["failed", "crashed"].contains(how)
            if fails { repo.failAfterBytes = 70_000_000 }
            var stop = false
            XCTAssertThrowsError(try Backup.run(repo, cancelled: { stop }, cause: { how == "stopped" ? .stopped : .interrupted }, progress: { stop = !fails && $0.bytesStored > 30_000_000 }))
            repo.endWriting()
            if how == "crashed" { try before.write(to: URL(fileURLWithPath: log)) }
            XCTAssertGreaterThan(try s.open().waitingBytes(), 20_000_000, how)
            s.plugIn()

            XCTAssertEqual(try needed(0), ["interrupted", "crashed"].contains(how), how)
            XCTAssertEqual(try needed(0.1), how != "stopped", how)
            XCTAssertEqual(try needed(23), how != "stopped", how)
            XCTAssertTrue(try needed(24.1), how)

            // With a schedule, it doesn't wait for the next time. Unless the user stopped it.
            s.config.schedule = Schedule()
            (s.config.schedule!.kind, s.config.schedule!.since) = (.daily, Date())
            let time = Calendar.current.dateComponents([.hour, .minute], from: Date() - 3600)
            s.config.schedule!.time = time.hour! * 60 + time.minute!
            try s.home.save(s.config)
            _ = Scheduler.run(home: s.home, now: { Date() + 360 }, onBattery: false)
            XCTAssertEqual(try s.open().waitingBytes() == 0, how != "stopped", how)
            if how == "stopped" { _ = Scheduler.run(home: s.home, now: { Date() + 86400 }, onBattery: false) }
            XCTAssertEqual(try s.open().waitingBytes(), 0, how)
            try s.assertRestores()
            let count = s.home.activities("Test").count
            _ = Scheduler.run(home: s.home, now: { Date() + 720 }, onBattery: false)
            XCTAssertEqual(s.home.activities("Test").count, count, "once is enough")
            s.config.schedule = nil
            try s.home.save(s.config)
            XCTAssertFalse(try needed(48), how)
        }
    }

    /// No backups again and again when there is nothing to copy, or it can't be copied.
    func testNothingToCopy() throws {
        let s = try Sandbox()
        try s.write("a", "1")
        _ = try s.create()
        try s.backup()
        s.unplug()
        // It stopped before anything was kept.
        let repo = try s.open()
        repo.failAfterBytes = 0
        XCTAssertThrowsError(try Backup.run(repo))
        repo.endWriting()
        s.plugIn()
        XCTAssertTrue(Disk.exists(repo.waitingFolder))
        XCTAssertFalse(Repository.isWaiting(s.config, s.home))

        // It fails every time, for 10 days. Looked at every five minutes.
        var weekly = Schedule()
        (weekly.kind, weekly.weekdays, weekly.since) = (.weekly, [2], at("2026-12-01 00:00"))
        for hasSchedule in [false, true] {
            var log: [Activity] = [], tries: [Date] = []
            for i in 0..<(10 * 288) {
                let now = at("2026-12-20 12:00") + Double(i) * 300
                guard hasSchedule ? weekly.isDue(now, attempts: log, waiting: true, calendar: calendar) : weekly.shouldCopy(now, attempts: log, waiting: true) else { continue }
                var a = Activity(started: now, finished: now)
                a.error = "x"
                log.append(a)
                tries.append(now)
            }
            XCTAssertLessThan(tries.count, 40)
            XCTAssertGreaterThan(tries.count, 14, "at least once a day")
        }
    }

    /// Weak Wi-Fi: the drive is there, and goes away while something is written to it.
    func testDriveGoesAwayHalfway() throws {
        let s = try Sandbox()
        try s.write("a", "1")
        try daily(s)
        _ = try s.create()
        func run(leaving: Bool = false) -> [Notice] {
            var asked = 0
            defer { if leaving { s.plugIn() } }
            // It is asked once before it looks for the drive.
            return Scheduler.run(home: s.home, onBattery: false, cancelled: { asked += 1; if leaving && asked == 2 { s.unplug() }; return nil })
        }
        for _ in 0..<8 { XCTAssertEqual(run(leaving: true), []) }
        XCTAssertEqual(s.home.activities("Test").map(\.cause), [.unreachable], "one line")
        XCTAssertNotNil(s.home.activities("Test").last?.error)
        XCTAssertEqual(run(), [])
        XCTAssertEqual(try s.open().completeRuns().count, 1, "it didn't give up")

        // The same while it copies what was backed up without the drive.
        s.unplug()
        try s.write("a", random(1_000_000))
        XCTAssertTrue(try s.backup().offline)
        s.plugIn()
        for _ in 0..<8 { XCTAssertEqual(run(leaving: true), []) }
        XCTAssertEqual(s.home.activities("Test").map(\.cause), [.unreachable, nil, nil, .unreachable])
        XCTAssertEqual(run(), [])
        XCTAssertEqual(try s.open().waitingBytes(), 0)
        try s.assertRestores()
    }

    /// A drive that answers with an error isn't away. Then trying again may not help.
    func testDriveWithAnError() throws {
        let s = try Sandbox()
        try s.write("a", "1")
        _ = try s.create()
        try s.backup()
        s.unplug()
        for i in 0..<3 { try s.write("new\(i)", random(100_000)) }
        try s.backup()
        s.plugIn()
        func fail(_ change: (Repository) -> Void) throws {
            let repo = try s.open()
            change(repo)
            XCTAssertThrowsError(try Backup.run(repo))
        }
        try fail { $0.failAfterCopying = 1000 }
        XCTAssertNil(try XCTUnwrap(s.home.activities("Test").last).cause)
        var repo = try s.open()
        XCTAssertFalse(repo.wentAway(BackupError("", code: EIO)))
        XCTAssertFalse(repo.wentAway(BackupError("", code: ENXIO)), "what macOS says when a network drive is full")
        XCTAssertTrue(repo.wentAway(BackupError("", code: ETIMEDOUT)))
        s.unplug()
        repo = try s.open()
        for error in [BackupError("", code: EIO), BackupError("", code: ENXIO), BackupError("", code: ENOENT)] { XCTAssertTrue(repo.wentAway(error)) }
    }

    func testDriveAwayAfterTheFirstBackup() throws {
        let s = try Sandbox()
        try s.write("a", "1")
        try daily(s) { $0.retries = 1 }
        _ = try s.create()
        func run(_ hours: Double) -> [Notice] { Scheduler.run(home: s.home, now: { Date() + hours * 3600 }, onBattery: false) }
        XCTAssertEqual(run(0).count, 0)
        rename(s.share, s.root + "/away")
        try s.write("a", "2")
        XCTAssertEqual(run(24).count, 0)
        XCTAssertEqual(s.home.activities("Test").map { $0.offline ?? false }, [false, true])
        XCTAssertGreaterThan(try s.open().waitingBytes(), 0)
        // The clock of the log is real, so all attempts count for today.
        XCTAssertEqual(run(0).count, 0)
        XCTAssertEqual(s.home.activities("Test").count, 2, "once is enough while the drive is away")
        rename(s.root + "/away", s.share)
        XCTAssertEqual(run(0).count, 0)
        XCTAssertEqual(s.home.activities("Test").map { $0.offline ?? false }, [false, true, false], "doesn't wait for tomorrow")
        XCTAssertEqual(try s.open().waitingBytes(), 0)
        XCTAssertEqual(run(0).count, 0)
        XCTAssertEqual(s.home.activities("Test").count, 3)

        rename(s.share, s.root + "/away")
        XCTAssertEqual(run(4 * 24), [])
        XCTAssertEqual(run(4 * 24 + 2).map(\.title), ["“Test” is waiting for its drive"])
        // The backup is gone although the drive is there. That doesn't go away by waiting.
        try FileManager.default.createDirectory(atPath: s.share, withIntermediateDirectories: true)
        XCTAssertEqual(run(0).count, 0)
        XCTAssertNotNil(s.home.activities("Test").last?.error)
        XCTAssertNil(s.home.activities("Test").last?.cause)
        XCTAssertEqual(run(0.1).count, 1)
    }

    func testFailuresAndStopping() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        try daily(s) { $0.retries = 1 }
        _ = try s.create()
        // Not something that passes by itself: the backup is there, but broken.
        let info = s.destination + "/repository.json"
        let good = try Data(contentsOf: URL(fileURLWithPath: info))
        try Data("{}".utf8).write(to: URL(fileURLWithPath: info))
        XCTAssertEqual(Scheduler.run(home: s.home, onBattery: false).count, 0, "it will try again")
        XCTAssertEqual(Scheduler.run(home: s.home, now: { Date() + 301 }, onBattery: false).count, 1, "now it gives up, and says so")
        XCTAssertEqual(s.home.activities("Test").count, 2)
        _ = Scheduler.run(home: s.home, now: { Date() + 700 }, onBattery: false)
        XCTAssertEqual(s.home.activities("Test").count, 2)
        try good.write(to: URL(fileURLWithPath: info))

        var asked = 0
        _ = Scheduler.run(home: s.home, now: { Date() + 86400 }, onBattery: false, cancelled: { asked += 1; return asked > 1 ? .interrupted : nil })
        XCTAssertEqual(s.home.activities("Test").last?.cause, .interrupted)
        _ = Scheduler.run(home: s.home, now: { Date() + 86400 }, onBattery: false)
        XCTAssertNil(s.home.activities("Test").last?.error, "goes on after a restart")
    }

    /// Such as a rebuild that takes an hour.
    func testAnotherProcessHere() throws {
        let s = try Sandbox()
        try s.write("a", "1")
        try daily(s)
        _ = try s.create()
        let other = try s.open()
        try other.lock()
        for i in 0..<8 { XCTAssertEqual(Scheduler.run(home: s.home, now: { Date() + Double(i) * 300 }, onBattery: false), []) }
        XCTAssertThrowsError(try s.backup()) { XCTAssertTrue($0 is Repository.BusyHere, "\($0)") }
        XCTAssertEqual(s.home.activities("Test").count, 0)
        // Only much later it is news, with the reason.
        let late = [0, 0.05].flatMap { days in Scheduler.run(home: s.home, now: { Date() + (4 + days) * 86400 }, onBattery: false) }
        XCTAssertEqual(late.count, 1)
        XCTAssertTrue(late.first?.message.contains("another TurnBackTime process") ?? false, "\(late)")
        other.unlock()
        XCTAssertEqual(Scheduler.run(home: s.home, onBattery: false), [])
        XCTAssertEqual(try s.open().completeRuns().count, 1, "right after it")
    }

    /// The next scheduled time can come before the last retry.
    func testFailingWithLongWaits() throws {
        let start = at("2026-12-20 12:00"), s = try Sandbox()
        // Whatever the page with the settings offers.
        for hours in [1, 4, 24] { for retries in [0, 1, 3, 5, 10] { for minutes in [5, 10, 30, 60] {
            var schedule = Schedule(), log: [Activity] = [], news: [Date] = [], heard: [Date] = []
            (schedule.hours, schedule.retries, schedule.retryMinutes, schedule.since) = (hours, retries, minutes, start)
            s.config.name = "\(hours) \(retries) \(minutes)"
            try s.home.save(s.config)
            for i in 0..<(3 * 288) {
                let now = start + Double(i) * 300
                guard schedule.isDue(now, attempts: log, calendar: calendar) else { continue }
                var a = Activity(started: now, finished: now)
                a.error = "x"
                log.append(a)
                guard schedule.isNews(now, attempts: log) else { continue }
                news.append(now)
                var r = Reminders(s.home, s.config, now: now)
                r.failed("x")
                r.save()
                heard += r.notices.map { _ in now }
            }
            XCTAssertLessThanOrEqual(news.count, 3 * 24 / hours, "at most once for every time it was due, also when the error is another one: \(s.config.name)")
            XCTAssertEqual(try XCTUnwrap(news.first, s.config.name), log[0].finished + Double(retries * minutes) * 60, "after all the retries: \(s.config.name)")
            XCTAssertTrue((2...3).contains(heard.count), "about once a day: \(s.config.name) \(heard)")
        } } }
    }

    /// Every hour for years, with files that can't be read each time.
    func testLongLog() throws {
        let s = try Sandbox(), limit = Home.mostLogBytes
        defer { Home.mostLogBytes = limit }
        try s.home.save(s.config)
        let path = s.home.folder("Test") + "/activity.jsonl", start = Date() - 5000 * 3600
        func add(_ hour: Int, _ warnings: Int = 0, _ change: (inout Activity) -> Void = { _ in }) {
            var a = Activity(started: start + Double(hour) * 3600, finished: start + Double(hour) * 3600)
            a.warnings = (0..<warnings).map { "Can't open /a/folder/file\($0): Permission denied" }
            change(&a)
            s.home.add(a, to: "Test")
        }
        func size() throws -> Int64 { try Disk.status(path).st_size }
        Home.mostLogBytes = 200_000
        add(0)  // the last one on the drive
        add(1) { $0.finished = Date() + 1e8 }  // the clock was ahead
        add(2) { $0.offline = true }  // the last one that went well
        for hour in 3..<4000 { add(hour) { $0.error = "x" } }
        XCTAssertLessThan(try size(), 200_200)
        var log = s.home.activities("Test")
        XCTAssertGreaterThan(log.count, 700)
        XCTAssertEqual(log.prefix(2).map(\.offline), [nil, true])
        XCTAssertEqual(s.home.lastOnTheDrive("Test").timeIntervalSince(start), 0, accuracy: 0.001)
        XCTAssertEqual(log.dropFirst(2).map { Int((($0.finished.timeIntervalSince(start)) / 3600).rounded()) }, Array((4000 - log.count + 2)..<4000), "without a gap")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: s.home.folder("Test")).sorted(), ["activity.jsonl", "config.json"])

        // At least what the app shows, however large that is. Then every new line takes the place of an old one.
        for hour in 4000..<4300 { add(hour, 200) }
        log = s.home.activities("Test")
        XCTAssertEqual(log.count, 200 + 1, "and the last one before those that went well")
        XCTAssertEqual(log.last?.warnings.count, 200)
        let stamp = s.home.activityStamp("Test"), before = try size()
        add(4300, 200)
        XCTAssertEqual(try size(), before)
        XCTAssertNotEqual(s.home.activityStamp("Test"), stamp, "or the app wouldn't show it")

        // The same for cleanups.
        for hour in 0..<3000 { add(hour) { ($0.cleanup, $0.error) = (.init(), hour == 5 ? nil : "x") } }
        XCTAssertLessThan(s.home.cleanups("Test").count, 1500)
        XCTAssertNil(s.home.cleanups("Test").first?.error)
        XCTAssertLessThanOrEqual(limit, 4_000_000)
    }

    /// Several processes add lines, while each of them can also shorten the log.
    func testLogFromManyAtOnce() throws {
        let s = try Sandbox(), limit = Home.mostLogBytes
        defer { Home.mostLogBytes = limit }
        try s.home.save(s.config)
        Home.mostLogBytes = 1000  // so nearly every line shortens it
        let home = s.home, each = 150
        DispatchQueue.concurrentPerform(iterations: 8) { n in
            for i in 0..<each {
                var a = Activity(started: Date(), finished: Date())
                a.error = "\(n) \(i)"
                home.add(a, to: "Test")
            }
        }
        let log = home.activities("Test").compactMap { $0.error?.split(separator: " ").compactMap { Int($0) } }
        XCTAssertEqual(log.count, 200)
        for n in 0..<8 {
            let mine = log.filter { $0[0] == n }.map { $0[1] }
            XCTAssertEqual(mine, Array((each - mine.count)..<each), "nothing in between is lost")
        }
    }

    func testRunningElsewhere() throws {
        let s = try Sandbox()
        _ = try s.create()
        s.home.setRunning(Running(process: 1, started: Date()), "Test")
        XCTAssertNil(s.home.running("Test"), "a number that belongs to another program now")
        s.home.setRunning(Running(process: getpid(), started: Date(), filesSeen: 7), "Test")
        XCTAssertEqual(s.home.running("Test")?.filesSeen, 7)
        s.home.setRunning(nil, "Test")
        XCTAssertNil(s.home.running("Test"))
    }
}
