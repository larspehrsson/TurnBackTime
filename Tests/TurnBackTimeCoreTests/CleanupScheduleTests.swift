import XCTest
@testable import TurnBackTimeCore

/// Cleaning up without the user starting it.
final class CleanupScheduleTests: XCTestCase {
    /// Due every hour, with old versions that don't have to be kept at all. The log has the real
    /// time, so a later hour is one in which nothing was done yet.
    private func sandbox(_ change: (inout Schedule) -> Void = { _ in }) throws -> Sandbox {
        let s = try Sandbox()
        (s.config.keepVersions, s.config.keepDays) = (1, 0)
        var schedule = Schedule()
        (schedule.kind, schedule.hours, schedule.since) = (.hours, 1, Date() - 86400)
        // The hour begins now, or a few minutes later could be the next one.
        schedule.start = Calendar.current.component(.minute, from: Date())
        change(&schedule)
        s.config.cleanupSchedule = schedule
        _ = try s.create()
        return s
    }

    private func versions(_ s: Sandbox, _ count: Int = 3) throws {
        for _ in 0..<count { try s.write("a", random(5000)); try s.backup() }
    }

    @discardableResult
    private func run(_ s: Sandbox, hours: Double = 0, onBattery: Bool = false, cancelled: @escaping () -> Activity.Cause? = { nil }, solved: ([String]) -> Void = { _ in }) -> [Notice] {
        Scheduler.run(home: s.home, now: { Date() + hours * 3600 }, onBattery: onBattery, cancelled: cancelled, solved: solved)
    }

    private func count(_ s: Sandbox) throws -> Int { try s.open().versions(of: s.source + "/a").count }

    func testRuns() throws {
        let s = try sandbox()
        XCTAssertTrue(s.config.needsAgent)
        XCTAssertEqual(run(s), [])
        XCTAssertEqual(s.home.cleanups("Test").count, 0, "nothing was backed up yet")
        try versions(s)
        let backups = s.home.activities("Test").count, stamp = s.home.activityStamp("Test")
        XCTAssertEqual(run(s), [])
        XCTAssertEqual(try count(s), 1)
        let log = s.home.cleanups("Test")
        XCTAssertEqual(log.map(\.cleanup?.versions), [2])
        XCTAssertNil(log[0].error)
        XCTAssertEqual(s.home.activities("Test").count, backups, "it isn't a backup")
        XCTAssertNotEqual(s.home.activityStamp("Test"), stamp, "or the app wouldn't show it")
        XCTAssertNotNil(try s.open().log().first?.cleanup)
        XCTAssertEqual(try s.open().log().count, backups + 1)
        XCTAssertNil(s.home.running("Test"))

        try versions(s, 1)
        run(s)
        XCTAssertEqual(try count(s), 2, "once an hour is enough")
        run(s, hours: 1)
        XCTAssertEqual(try count(s), 1)
        try s.assertRestores()
        XCTAssertEqual(try s.open().verify().problems, [])
    }

    /// Nothing is ever deleted by itself unless somebody chose that, on this Mac.
    func testOnlyWhenChosen() throws {
        let s = try sandbox()
        s.config.cleanupSchedule = nil
        try s.home.save(s.config)
        try versions(s)
        run(s, hours: 24 * 400)
        XCTAssertEqual(try count(s), 3)
        XCTAssertEqual(s.home.cleanups("Test").count, 0)

        s.config.cleanupSchedule = Schedule()
        s.config.schedule = Schedule()
        try s.home.save(s.config)
        try s.backup()
        try FileManager.default.removeItem(atPath: s.home.path)
        let config = try s.connect().config
        XCTAssertNil(config.cleanupSchedule, "a new Mac")
        XCTAssertNil(config.schedule)
        XCTAssertEqual(config.keepVersions, 1)
    }

    func testNotBeforeItsTime() throws {
        let s = try sandbox { $0.since = Date() + 60 }
        try versions(s)
        run(s)
        XCTAssertEqual(try count(s), 3, "a time from before it was set wasn't missed")
        run(s, hours: 2)
        XCTAssertEqual(try count(s), 1)
    }

    func testOnBattery() throws {
        let s = try sandbox { $0.onlyOnPower = true }
        try versions(s)
        run(s, onBattery: true)
        XCTAssertEqual(try count(s), 3)
        run(s)
        XCTAssertEqual(try count(s), 1)
    }

    /// The old versions may be all there is.
    func testOnlyAfterACompleteBackup() throws {
        let s = try sandbox()
        try versions(s)
        func add(_ change: (inout Activity) -> Void) {
            var a = Activity(started: Date(), finished: Date())
            change(&a)
            s.home.add(a, to: "Test")
        }
        for cause in [nil, .stopped, .interrupted, .unreachable, .busy] as [Activity.Cause?] {
            add { ($0.error, $0.cause) = ("x", cause) }
            run(s)
            XCTAssertEqual(try count(s), 3, "\(String(describing: cause))")
        }
        s.unplug()
        try versions(s, 1)
        XCTAssertEqual(s.home.activities("Test").last?.offline, true)
        run(s)
        s.plugIn()
        run(s)
        XCTAssertEqual(try count(s), 4, "still not on the drive")
        XCTAssertEqual(s.home.cleanups("Test").count, 0)
        try s.backup()
        run(s)
        XCTAssertEqual(try count(s), 1)
    }

    func testWithABackupSchedule() throws {
        let s = try sandbox()
        s.config.schedule = s.config.cleanupSchedule
        try s.home.save(s.config)
        try versions(s)
        try s.write("a", "new")
        run(s, hours: 1)
        XCTAssertEqual(s.home.activities("Test").count, 4)
        XCTAssertEqual(try count(s), 1, "right after the backup")
        XCTAssertEqual(try String(contentsOfFile: s.restore("a").0, encoding: .utf8), "new")
    }

    /// Nobody asked for it, so nobody hears that it has to wait.
    func testWaits() throws {
        let s = try sandbox()
        try versions(s)
        s.unplug()
        XCTAssertEqual(run(s), [])
        s.plugIn()

        // Another computer is at work.
        let lock = s.destination + "/lock"
        try JSONEncoder().encode(Repository.Lock(machine: "other", host: "Other", since: Date(), token: "x", beat: 1)).write(to: URL(fileURLWithPath: lock))
        XCTAssertEqual(run(s), [])
        unlink(lock)

        // So is another process on this Mac.
        let other = try s.open()
        try other.lock()
        XCTAssertEqual(run(s), [])
        other.unlock()

        // A restore or a check needs what would be deleted.
        try autoreleasepool {
            let first = try s.open().keepFromCleanup(), second = try s.open().keepFromCleanup()
            XCTAssertNotNil(first)
            XCTAssertNotNil(second, "several can read")
            XCTAssertEqual(run(s), [])
            XCTAssertThrowsError(try s.open().cleanup()) { XCTAssertTrue($0 is Repository.Busy, "\($0)") }
            withExtendedLifetime((first, second)) {}
        }
        XCTAssertEqual(try count(s), 3)
        XCTAssertEqual(s.home.cleanups("Test").count, 0, "not a line every five minutes")
        run(s)
        XCTAssertEqual(try count(s), 1)
    }

    func testNoCleanupWhileReading() throws {
        let s = try sandbox()
        try versions(s)
        var refused = 0
        func tryIt() { do { _ = try s.open().cleanup() } catch { refused += error is Repository.Busy ? 1 : 0 } }
        _ = try s.open().verify(progress: { _ in tryIt() })
        XCTAssertGreaterThan(refused, 0)
        refused = 0
        _ = try Restore.run(s.open(), path: s.source, to: s.root + "/there") { _ in tryIt() }
        XCTAssertGreaterThan(refused, 0)
        XCTAssertEqual(try count(s), 3)
        _ = try s.open().cleanup()
        XCTAssertEqual(try count(s), 1)
    }

    /// Stopped at any moment, nothing is deleted.
    func testStopping() throws {
        let s = try sandbox()
        s.maxFileSize = 1 << 20
        // In every data file, some of it has to be moved.
        for i in 0..<4 { try s.write("steady\(i)", random(200_000)); try s.write("a", random(700_000)); try s.backup() }
        let before = try s.open().catalog.db.number("SELECT count(*) FROM versions")
        var steps = 0
        while true {
            var asked = 0
            do {
                _ = try s.open().cleanup(minimumWaste: 0, cancelled: { asked += 1; return asked > steps }, cause: { .interrupted })
                break
            } catch {
                XCTAssertTrue(error is Cancelled, "\(error)")
                XCTAssertEqual(try s.open().catalog.db.number("SELECT count(*) FROM versions"), before)
                XCTAssertNil(s.home.running("Test"))
            }
            steps += 1
            guard steps < 200 else { return XCTFail("never got through") }
        }
        XCTAssertGreaterThan(steps, 2)
        XCTAssertEqual(s.home.cleanups("Test").dropLast().compactMap(\.cause).filter { $0 == .interrupted }.count, steps)
        try s.assertRestores()
        XCTAssertEqual(try s.open().verify().problems, [])
    }

    func testStoppedByTheUserOrAtLogout() throws {
        let s = try sandbox()
        try versions(s)
        // Not yet when it looks for what to do, but as soon as the cleanup asks. After that it stays so.
        func stop(_ cause: Activity.Cause) -> () -> Activity.Cause? {
            var isStopped = false
            return {
                isStopped = isStopped || s.home.running("Test") != nil
                return isStopped ? cause : nil
            }
        }
        run(s, cancelled: stop(.interrupted))
        XCTAssertEqual(s.home.cleanups("Test").map(\.cause), [.interrupted])
        run(s, cancelled: stop(.stopped))
        XCTAssertEqual(s.home.cleanups("Test").map(\.cause), [.interrupted, .stopped], "goes on after a restart")
        XCTAssertEqual(run(s), [])
        XCTAssertEqual(try count(s), 3, "the user doesn't want it now")
        run(s, hours: 1)
        XCTAssertEqual(try count(s), 1)
    }

    func testTellsAboutProblems() throws {
        let s = try sandbox { $0.retries = 1 }
        try versions(s)
        let info = s.destination + "/repository.json", good = try Data(contentsOf: URL(fileURLWithPath: info))
        try Data("{}".utf8).write(to: URL(fileURLWithPath: info))
        XCTAssertEqual(run(s), [], "it will try again")
        XCTAssertEqual(run(s), [], "not yet")
        XCTAssertEqual(s.home.cleanups("Test").count, 1)
        XCTAssertEqual(run(s, hours: 0.09).map(\.title), ["“Test” wasn't cleaned up"])
        XCTAssertEqual(run(s, hours: 0.2), [])
        XCTAssertEqual(s.home.cleanups("Test").count, 2)
        try good.write(to: URL(fileURLWithPath: info))
        var solved: [String] = []
        XCTAssertEqual(run(s, hours: 1, solved: { solved += $0 }), [])
        XCTAssertEqual(solved, ["Test/cleanup"])
        XCTAssertEqual(try count(s), 1)
        run(s, hours: 2, solved: { solved += $0 })
        XCTAssertEqual(solved.count, 1, "there is nothing left to take back")
    }

    /// While the clock was ahead, cleanups failed. Those don't count when it is right again.
    func testFailedWhileTheClockWasAhead() throws {
        let s = try sandbox { $0.retries = 3 }
        try versions(s)
        for i in 0..<4 {
            var a = Activity(started: Date() + 40 * 86400 + Double(i) * 600, finished: Date() + 40 * 86400 + Double(i) * 600)
            (a.cleanup, a.error) = (.init(), "Nothing was deleted. Check the clocks of both")
            s.home.add(a, to: "Test")
        }
        try Data("{}".utf8).write(to: URL(fileURLWithPath: s.destination + "/repository.json"))
        let said = [0, 0.09, 0.18, 0.27, 0.36, 0.45].map { run(s, hours: $0).count }
        XCTAssertEqual(said, [0, 0, 0, 1, 0, 0], "only after all the retries")
    }

    /// Damage that a cleanup finds is news once, and not every week.
    func testTellsAboutDamageOnce() throws {
        let s = try sandbox()
        try s.write("steady", random(20 << 20))
        try versions(s, 1)
        for _ in 0..<2 { try s.write("large", random(30 << 20)); try s.backup() }
        let repo = try s.open()
        let v = try repo.catalog.versions(where: "node=?", [.int(repo.find(s.source + "/steady").node)])[0]
        try s.damage(s.destination + "/data-0001", at: repo.catalog.object(v.chunks[2]).location.offset + 5000)
        try s.write("large", "small now")
        try s.backup()
        XCTAssertEqual(run(s).map(\.title), ["“Test” was cleaned up, but with problems"])
        XCTAssertEqual(s.home.cleanups("Test").last?.warnings.count, 1)
        XCTAssertEqual(run(s, hours: 1), [])
        XCTAssertEqual(s.home.cleanups("Test").count, 2)
        XCTAssertEqual(try s.open().verify(repairing: true).problems, [])
        XCTAssertEqual(run(s, hours: 2), [])
        XCTAssertEqual(s.home.cleanups("Test").last?.warnings, [])
        try s.assertRestores()
    }

    /// The other computers have settings of their own, and those count for their files.
    func testOtherComputers() throws {
        let s = try Sandbox(), a = try SharingTests.Machine("a", s), b = try SharingTests.Machine("b", s)
        try a.create()
        for i in 0..<3 { try a.write("f", "a\(i)"); try a.backup() }
        try b.join()
        for i in 0..<3 { try b.write("f", "b\(i)"); try b.backup() }
        try a.backup()
        var config = try a.home.load("Test")
        (config.keepVersions, config.keepDays, config.cleanupSchedule) = (1, 0, Schedule())
        config.cleanupSchedule?.since = Date() - 2 * 86400
        try a.home.save(config)
        _ = Scheduler.run(home: a.home, onBattery: false)
        XCTAssertEqual(a.home.cleanups("Test").map(\.cleanup?.versions), [2])
        XCTAssertEqual(try a.versions().values.map(\.count), [1])
        try b.backup()
        XCTAssertEqual(try b.versions().values.map(\.count), [3])
    }

    func testSettings() throws {
        var c = BackupConfig(name: "a", destination: "/x/a.turnbacktime", sources: ["/y"])
        XCTAssertNil(c.cleanupSchedule)
        c.remindDays = 0
        XCTAssertFalse(c.needsAgent)
        c.cleanupSchedule = Schedule()
        c.cleanupSchedule?.since = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(c.needsAgent)
        XCTAssertEqual(try JSON.decoder().decode(BackupConfig.self, from: JSON.encoder().encode(c)), c)
        c.cleanupSchedule?.kind = .weekly
        c.cleanupSchedule?.weekdays = []
        XCTAssertThrowsError(try c.validate())
    }

    /// A year ahead, everything looks old enough to delete.
    func testClockIsAhead() throws {
        let s = try Sandbox(), b = try SharingTests.Machine("b", s), year = 365 * 86400.0
        defer { Repository.clockAheadForTests = 0 }
        s.config.keepVersions = 2
        s.config.cleanupSchedule = Schedule()
        (s.config.cleanupSchedule!.kind, s.config.cleanupSchedule!.hours, s.config.cleanupSchedule!.since) = (.hours, 1, Date() - 86400)
        try s.write("gone", "gone")
        _ = try s.create()
        for i in 0..<5 { try s.write("a", "\(i)"); try s.backup() }
        try b.write("b", "b")
        _ = try Repository.connect(to: b.destination, password: s.password, as: .new(sources: [b.source]), home: b.home)
        try b.backup()
        try s.delete("gone")
        try s.backup()
        // The last backup of this Mac has the wrong date too, as when the schedule makes one and then cleans up.
        try s.open().catalog.db.run("UPDATE runs SET finished=finished+? WHERE id=(SELECT max(id) FROM runs)", [.text(String(year))])
        Repository.clockAheadForTests = year

        XCTAssertGreaterThan(try s.open().cleanup(dryRun: true, minimumWaste: 0, now: Date() + year).expiredVersions, 0, "only shows it")
        XCTAssertThrowsError(try s.open().cleanup(minimumWaste: 0, now: Date() + year)) { XCTAssertTrue("\($0)".hasPrefix("Nothing was deleted. This Mac says"), "\($0)") }
        let other = try XCTUnwrap(try s.open().others().first)
        XCTAssertThrowsError(try s.open().cleanup(removing: other, now: Date() + year))
        XCTAssertEqual(try s.open().others().count, 1)
        var notices: [Notice] = []
        for _ in 0..<10 { notices += Scheduler.run(home: s.home, now: { Date() + year }, onBattery: false).filter { $0.kind == .cleanup } }
        XCTAssertEqual(notices, [], "not before it tried again")
        XCTAssertNotNil(s.home.cleanups("Test").last?.error)
        XCTAssertEqual(try s.open().versions(of: s.source + "/a").count, 5)
        XCTAssertEqual(try s.restore("gone").1.restored, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: s.destination).filter { $0.contains("probe") }, [])
        XCTAssertEqual(try s.open().cleanup(purging: s.source + "/gone", now: Date() + year).purgedFiles, 1, "that has nothing to do with dates")

        // A few hours are no reason, and neither is a clock that is behind.
        for hours in [-1000.0, 23] {
            Repository.clockAheadForTests = hours * 3600
            XCTAssertEqual(try s.open().cleanup(minimumWaste: 0).expiredVersions, 0)
        }
        Repository.clockAheadForTests = 0
        XCTAssertEqual(try s.open().cleanup(minimumWaste: 0, now: Date() + 31 * 86400).expiredVersions, 3)
    }

    /// The clock of the drive is behind, for example in 1970 after a power cut. That doesn't stop cleaning up for good.
    func testClockOfTheDriveIsBehind() throws {
        defer { Repository.clockAheadForTests = 0 }
        // By how many days, and how many there are between two backups.
        for (days, interval, isDone) in [(3.0, 1.0, true), (30, 7, true), (365, 7, true), (365, 31, true), (20000, 1, true), (10, 7, false)] {
            let s = try Sandbox()
            s.config.keepVersions = 2
            _ = try s.create()
            for i in 0..<60 where i < 12 || Double(i) * interval < days + interval { try s.write("a", "\(i)"); try s.backup() }
            let repo = try s.open(), last = try XCTUnwrap(try repo.completeRuns().first).id
            // The drive has the real time here, and the Mac is ahead with all of it. Since 1970, there was no backup before it.
            try repo.catalog.db.run("UPDATE runs SET finished=?-(?-id)*?", [.text(String(Date().timeIntervalSince1970 + (days - 0.01) * 86400)), .int(last), .text(String(interval * 86400))])
            Repository.clockAheadForTests = days * 86400
            let label = "\(days) days behind, every \(interval) days"
            if isDone {
                XCTAssertNoThrow(XCTAssertGreaterThan(try s.open().cleanup(minimumWaste: 0, now: Date() + (days + 40) * 86400).expiredVersions, 0, label), label)
            } else {
                XCTAssertThrowsError(try s.open().cleanup(minimumWaste: 0, now: Date() + (days + 40) * 86400), label)
            }
        }
    }

    /// One backup was made with the wrong date.
    func testDatesOfBackups() throws {
        let s = try Sandbox(), year = 365 * 86400.0
        s.config.keepVersions = 1
        for name in ["gone", "a"] { try s.write(name, "1") }
        _ = try s.create()
        try s.backup()
        try s.delete("gone")
        try s.write("a", "2")
        try s.backup()
        func date(_ run: String, _ change: Double) throws { try s.open().catalog.db.run("UPDATE runs SET finished=finished+? WHERE id=\(run)", [.text(String(change))]) }
        // Years behind: what it saw go away wasn't deleted years ago.
        try date("2", -5 * year)
        XCTAssertEqual(try s.open().cleanup(minimumWaste: 0).expiredVersions, 0)
        XCTAssertEqual(try s.open().cleanup(minimumWaste: 0, now: Date() + 29 * 86400).expiredVersions, 0)
        XCTAssertEqual(try s.restore("gone").1.restored, 1)
        XCTAssertEqual(try s.open().cleanup(minimumWaste: 0, now: Date() + 31 * 86400).expiredVersions, 1, "the first version of a")
        XCTAssertEqual(try s.open().cleanup(minimumWaste: 0, now: Date() + 181 * 86400).expiredVersions, 1)

        // Years ahead: that keeps only what it replaced itself, and not what later ones did.
        try s.write("a", "3")
        try s.backup()
        try date("3", 50 * year)
        for i in 4...6 { try s.write("a", "\(i)"); try s.backup() }
        XCTAssertEqual(try s.open().cleanup(minimumWaste: 0, now: Date() + 31 * 86400).expiredVersions, 3)
        XCTAssertEqual(try s.open().versions(of: s.source + "/a").count, 2)
    }
}
