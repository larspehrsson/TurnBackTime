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
        let stopped = attempt("2026-12-20 12:10", "2026-12-20 12:12", "Stopped", .stopped)
        XCTAssertFalse(due("2026-12-20 12:20", here, stopped))
        XCTAssertTrue(due("2026-12-21 12:00", here, stopped), "stopped for today, not for ever")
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
