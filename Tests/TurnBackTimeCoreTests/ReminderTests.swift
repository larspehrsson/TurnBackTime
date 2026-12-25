import XCTest
@testable import TurnBackTimeCore

final class ReminderTests: XCTestCase {
    private var solved: [String] = []

    /// Looks at the schedule as macOS does every five minutes, some days from now.
    private func look(_ home: Home, _ days: Double = 0, onBattery: Bool = false) -> [Notice] {
        Scheduler.run(home: home, now: { Date() + days * 86400 }, onBattery: onBattery, solved: { self.solved += $0 })
    }

    /// Twice, because a Mac that just woke up gets an hour first.
    private func late(_ home: Home, _ days: Double, onBattery: Bool = false) -> [Notice] {
        XCTAssertEqual(look(home, days, onBattery: onBattery), [], "not at once")
        return look(home, days + 0.05, onBattery: onBattery)
    }

    /// Every hour, but with a time that is always in the past.
    private func hourly(_ s: Sandbox, _ change: (inout BackupConfig) -> Void = { _ in }) throws {
        s.config.schedule = Schedule()
        (s.config.schedule!.kind, s.config.schedule!.hours, s.config.schedule!.since) = (.hours, 1, Date() - 86400)
        change(&s.config)
        if Disk.exists(s.home.configPath("Test")) { try s.home.save(s.config) }
    }

    func testWhatIsLate() throws {
        let last = Date(timeIntervalSince1970: 1_800_000_000)
        func days(_ n: Double, _ change: (inout BackupConfig) -> Void) -> Int? {
            var c = BackupConfig(name: "a", destination: "/b", sources: ["/c"])
            change(&c)
            c.schedule?.since = last - 100 * 86400
            return c.daysLate(since: last, last + n * 86400)
        }
        XCTAssertEqual([2.9, 3, 10.5].map { days($0) { _ in } }, [nil, 3, 10], "without a schedule too")
        XCTAssertNil(days(100) { $0.remindDays = 0 })
        XCTAssertEqual(days(1) { $0.remindDays = 1; $0.schedule = Schedule() }, 1)
        // Once a week: only when one was missed.
        let weekday = Calendar.current.component(.weekday, from: last), time = Calendar.current.dateComponents([.hour, .minute], from: last - 600)
        func weekly(_ c: inout BackupConfig) {
            c.schedule = Schedule()
            (c.schedule!.kind, c.schedule!.weekdays, c.schedule!.time) = (.weekly, [weekday], time.hour! * 60 + time.minute!)
        }
        XCTAssertEqual([4, 6.9, 7.5].map { days($0, weekly) }, [nil, nil, 7])

        // From a version that didn't have these settings.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSON.encoder().encode(BackupConfig(name: "a", destination: "/b", sources: ["/c"], remindDays: 9, watchOthers: false))) as? [String: Any])
        (json["remindDays"], json["watchOthers"]) = (nil, nil)
        let old = try JSON.decoder().decode(BackupConfig.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual([old.remindDays, old.watchOthers ? 1 : 0], [3, 1])
    }

    func testWithoutASchedule() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        _ = try s.create()
        try s.backup()
        XCTAssertEqual(look(s.home, 2.9), [])
        let n = late(s.home, 3)
        XCTAssertEqual(n, [Notice(kind: .overdue, backup: "Test", title: "“Test” hasn't been backed up for 3 days", message: "It has no schedule, so it only runs when you start it.")])
        XCTAssertEqual(look(s.home, 3.5), [])
        XCTAssertEqual(look(s.home, 4.1).count, 1, "once a day")
        XCTAssertEqual(solved, [])
        XCTAssertEqual(look(s.home), [])
        XCTAssertEqual(solved, ["Test/failed", "Test/overdue"], "it can be taken off the screen")
        XCTAssertEqual(look(s.home), [])
        XCTAssertEqual(solved.count, 2, "once")
        XCTAssertEqual(s.home.activities("Test").count, 1, "a reminder doesn't back up")
        s.config.remindDays = 0
        try s.home.save(s.config)
        XCTAssertEqual(look(s.home, 50) + look(s.home, 51), [])
    }

    func testReasons() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        try hourly(s) { $0.schedule!.onlyOnPower = true }
        _ = try s.create()
        try s.backup()
        XCTAssertEqual(late(s.home, 5, onBattery: true).map(\.message), ["It doesn't start on battery power, and this Mac isn't connected to power."])

        // Another computer that never lets go.
        try hourly(s) { $0.schedule!.onlyOnPower = false }
        let other = try SharingTests.Machine("b", s)
        try FileManager.default.createDirectory(atPath: other.source, withIntermediateDirectories: true)
        _ = try Repository.connect(to: other.destination, password: s.password, as: .new(sources: [other.source]), home: other.home)
        let holder = try other.open()
        try holder.beginWriting(log: { _ in })
        defer { holder.endWriting() }
        let busy = look(s.home, 6.2)
        XCTAssertEqual(busy.map(\.title), ["“Test” hasn't been backed up for 6 days"])
        XCTAssertFalse(busy.first?.message.hasPrefix("Open TurnBackTime") ?? true, "\(busy)")
    }

    /// A failure is news once a day, however often it is tried.
    func testSameFailure() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        try hourly(s) { $0.schedule!.retries = 0 }
        _ = try s.create()
        let info = s.destination + "/repository.json", good = try Data(contentsOf: URL(fileURLWithPath: info))
        try Data("{}".utf8).write(to: URL(fileURLWithPath: info))
        let first = look(s.home)
        XCTAssertEqual(first.map(\.id), ["Test/failed"])

        // The log has the real time, so this doesn't go through the schedule.
        func fails(_ hours: Double, _ error: String) -> [String] {
            var r = Reminders(s.home, s.config, now: Date() + hours * 3600)
            r.failed(error)
            r.save()
            return r.notices.map(\.message)
        }
        for hours in 1..<24 { XCTAssertEqual(fails(Double(hours), first[0].message), [], "\(hours)") }
        XCTAssertEqual(fails(23.5, "Something else"), ["Something else"], "that is news")
        XCTAssertEqual(fails(24.5, "Something else"), [])
        XCTAssertEqual(fails(48, "Something else"), ["Something else"], "still not solved")
        // Nothing more about it being late on the same day.
        XCTAssertEqual(look(s.home, 2.9) + look(s.home, 2.95), [])
        XCTAssertEqual(late(s.home, 3.1).map(\.message), [first[0].message], "the reason is in the log")

        XCTAssertEqual(solved, [])
        try good.write(to: URL(fileURLWithPath: info))
        try s.backup()
        XCTAssertEqual(look(s.home), [])
        XCTAssertEqual(solved, ["Test/failed", "Test/overdue"])
        XCTAssertEqual(fails(0, first[0].message).count, 1, "news again")
    }

    func testOnlyNewWarnings() throws {
        let s = try Sandbox()
        for name in ["a", "secret1", "secret2", "folder/x"] { try s.write(name, name) }
        chmod(s.source + "/secret1", 0)
        defer { for name in ["secret1", "secret2", "folder"] { chmod(s.source + "/" + name, 0o755) } }
        try hourly(s)
        _ = try s.create()
        let first = look(s.home)
        XCTAssertEqual(first.map(\.title), ["“Test” was backed up, but not everything"])
        XCTAssertTrue(first[0].message.contains("secret1") && !first[0].message.contains("more"), first[0].message)
        XCTAssertEqual(look(s.home, 0.05), [], "known by now")
        XCTAssertEqual(s.home.activities("Test").map(\.warnings.count), [1, 1])
        chmod(s.source + "/secret2", 0)
        chmod(s.source + "/folder", 0)
        let next = look(s.home, 0.1)
        XCTAssertEqual(next.count, 1)
        XCTAssertTrue(next[0].message.hasSuffix("And 2 more. See the Log.") && !next[0].message.contains("secret1"), next[0].message)

        // What the Log can leave out.
        let warnings = try XCTUnwrap(s.home.activities("Test").last?.warnings), all = ["folder", "secret1", "secret2"].map { s.source + "/" + $0 }
        XCTAssertEqual(Backup.notAllowed(in: warnings, s.config), all)
        s.config.excludedPaths = [all[0], all[1]]
        XCTAssertEqual(Backup.notAllowed(in: warnings, s.config), [all[2]])
        s.config.excludedPaths = all
        try s.home.save(s.config)
        XCTAssertEqual(try Backup.run(s.open()).warnings, [])
        let source = s.source
        XCTAssertEqual(Backup.notAllowed(in: [
            "Can't read attributes of \(source): Permission denied", "Can't read \(source)/b: Input/output error", "\(source)/c" + Backup.readsAgain, "Can't open /elsewhere/x: Permission denied",
        ], BackupConfig(name: "Test", destination: s.destination, sources: [source])), [])
        // A folder without readable attributes can have contents that are backed up.
        XCTAssertEqual(Backup.notAllowed(in: ["Can't read attributes of \(source)/folder: Permission denied", "Can't read attributes of \(source)/a: Operation not permitted"],
                                         BackupConfig(name: "Test", destination: s.destination, sources: [source])), [source + "/a"])
    }

    /// The backup is complete then, so nobody has to hear about it.
    func testNoCopyOfTheCatalog() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        try hourly(s)
        _ = try s.create()
        let inTheWay = s.destination + "/catalog.new"
        mkdir(inTheWay, 0o700)
        XCTAssertEqual(look(s.home), [])
        let last = try XCTUnwrap(s.home.activities("Test").last)
        XCTAssertNil(last.error)
        XCTAssertEqual(last.run?.newFiles, 1)
        XCTAssertEqual(last.warnings.count, 1)
        XCTAssertTrue(last.warnings.allSatisfy { $0.contains("the copy of the catalog on the drive couldn't be written") }, "\(last.warnings)")
        XCTAssertFalse(Disk.exists(s.destination + "/lock"))
        XCTAssertEqual(try s.open().verify().problems, [])
        try s.assertRestores()
        // The same after a cleanup, which has deleted what it had to.
        try s.write("a", "b")
        try s.backup()
        s.config.keepVersions = 1
        try s.home.save(s.config)
        let r = try s.open().cleanup(minimumWaste: 0, now: Date() + 400 * 86400)
        XCTAssertEqual(r.expiredVersions, 1)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(r.warnings.count, 1)
        XCTAssertNil(s.home.cleanups("Test").last?.error)
        XCTAssertEqual(s.home.cleanups("Test").last?.warnings, r.warnings)
        rmdir(inTheWay)
        XCTAssertEqual(try s.backup().warnings, [])
        XCTAssertTrue(Disk.exists(s.destination + "/catalog"))

        // The drive goes away at that moment.
        try s.write("a", "c")
        let repo = try s.open(), before = try repo.catalog.head().sequence
        repo.catalogCopyInterval = 0
        repo.lookedAtLock = { if let head = try? repo.catalog.head(), head.sequence > before, Disk.exists(s.share) { s.unplug() } }
        XCTAssertEqual(try Backup.run(repo).warnings.filter { $0.hasPrefix(Repository.notCopied) }.count, 1)
        XCTAssertNil(s.home.activities("Test").last?.error)
        try s.write("b", "b")
        XCTAssertTrue(try s.backup().offline)
        s.plugIn()
        XCTAssertEqual(try s.backup().warnings, [])
        XCTAssertEqual(try s.open().verify().problems, [])
        try s.assertRestores()
    }

    func testOtherComputers() throws {
        let s = try Sandbox(), b = try SharingTests.Machine("b", s)
        try s.write("a", "a")
        try hourly(s)
        _ = try s.create()
        XCTAssertEqual(look(s.home), [])
        try b.write("b", "b")
        _ = try Repository.connect(to: b.destination, password: s.password, as: .new(sources: [b.source]), home: b.home)
        XCTAssertEqual(look(s.home, 0.05), [], "it hasn't made any yet")
        try b.backup()
        XCTAssertEqual(look(s.home, 0.1), [])
        XCTAssertEqual(try s.open().othersLastRun().map(\.computer.name), ["b"])
        // This Mac is late as well then, because the log has the real time.
        func others(_ days: Double) -> [Notice] { look(s.home, days).filter { $0.kind == .other } }
        XCTAssertEqual(others(6), [])
        let n = others(8.1)
        XCTAssertEqual(n.map(\.title), ["“b” hasn't been backed up for 8 days"])
        XCTAssertNotEqual(n[0].computer, nil)
        XCTAssertEqual(others(9), [])
        XCTAssertEqual(others(15.2).count, 1, "once a week")
        XCTAssertEqual(solved, [])
        XCTAssertEqual(look(s.home, 0.2), [])
        XCTAssertEqual(solved.filter { $0.contains("other") }, [n[0].id])
        try hourly(s) { $0.watchOthers = false }
        XCTAssertEqual(others(30), [])
    }
}
