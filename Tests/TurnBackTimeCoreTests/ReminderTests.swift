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

        // Another computer isn't late right when it is due. Maybe it is waiting for this one.
        var config = BackupConfig(name: "a", destination: "/b", sources: ["/c"])
        weekly(&config)
        config.schedule!.since = .distantPast
        func other() -> [Int?] { [6.9, 7.1, 7.9, 8.1].map { Computer(id: 2, machine: "", name: "", root: 1, config: config).daysLate(since: last, last + $0 * 86400) } }
        XCTAssertEqual(other(), [nil, nil, nil, 8])
        config.schedule = nil
        XCTAssertEqual(other(), [nil, 7, 7, 8])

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

    /// The clock was a year ahead for a while, with a backup and a reminder in that time.
    func testClockWasAhead() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        _ = try s.create()
        try s.backup()
        XCTAssertEqual(late(s.home, 365).count, 1)
        s.home.add(Activity(started: Date() + 365 * 86400, finished: Date() + 365 * 86400), to: "Test")
        XCTAssertEqual(late(s.home, 3).map(\.title), ["“Test” hasn't been backed up for 3 days"])
        XCTAssertEqual(look(s.home, 3.5), [])
        XCTAssertEqual(look(s.home, 4.1).count, 1)
    }

    /// It takes longer than the few minutes that a line in the log may be ahead.
    func testLongBackup() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        try hourly(s)
        _ = try s.create()
        s.home.add(Activity(started: Date() - 5 * 86400, finished: Date() - 5 * 86400), to: "Test")
        for hours in [6.0, 4] {
            let count = s.home.activities("Test").count
            let notices = Scheduler.run(home: s.home, now: { s.home.activities("Test").count > count ? Date() : Date() - hours * 3600 }, onBattery: false)
            XCTAssertEqual(s.home.activities("Test").count, count + 1)
            XCTAssertEqual(notices, [])
        }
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

    /// The drive is away, and files don't fit on this Mac. Then they aren't backed up at all.
    func testNoRoomOnThisMac() throws {
        let s = try Sandbox()
        for name in ["a", "b", "big"] { try s.write(name, name) }
        try hourly(s)
        _ = try s.create()
        XCTAssertEqual(look(s.home), [])
        let disk = Repository.diskForTests
        defer { Repository.diskForTests = disk }
        s.unplug()
        try s.write("a", "aa")
        XCTAssertEqual(look(s.home, 0.05), [])
        XCTAssertNil(s.home.activities("Test").last?.waitingFiles)

        for name in ["a", "new"] { try s.write(name, random(100_000)) }
        Repository.diskForTests = (20_000_000_000, 250_000_000_000)
        XCTAssertEqual(look(s.home, 0.1), [Notice(kind: .room, backup: "Test", computer: nil, title: "“Test” doesn't fit on this Mac",
                                                  message: "2 files aren't backed up until the drive is back, because this Mac's disk is nearly full.")])
        XCTAssertEqual(look(s.home, 0.2) + look(s.home, -400) + look(s.home, 2.9), [], "once, also when the clock was wrong for a while")
        XCTAssertEqual(late(s.home, 3).map(\.message), ["The drive hasn't been there for 3 days. Everything new is only on this Mac until then, except 2 files that aren't backed up at all, because this Mac's disk is nearly full."])
        // It fits again.
        Repository.diskForTests = disk
        XCTAssertEqual(look(s.home, 4.2).map(\.message), ["The drive hasn't been there for 4 days. Everything new is only on this Mac until then."])
        XCTAssertEqual(solved, [])
        s.plugIn()
        XCTAssertEqual(look(s.home), [])
        XCTAssertEqual(solved.filter { $0.contains("room") }, ["Test/room"])

        // The limit in the settings, and a file that is larger. A week later, when the drive is away again.
        s.unplug()
        let big = open(s.source + "/big", O_WRONLY)
        XCTAssertEqual(ftruncate(big, 1_100_000_000), 0)
        close(big)
        s.config.offlineLimit = 1
        try s.home.save(s.config)
        XCTAssertEqual(look(s.home, 0.1), [])
        XCTAssertEqual(look(s.home, 7.2).map(\.message), ["1 file isn't backed up until the drive is back, because only 1 GB may wait on this Mac."])
        // On the drive again, while the clock was ahead. The files from before that don't count any more.
        var log = s.home.activities("Test"), reminders = Reminders(s.home, s.config, now: Date())
        log.append(Activity(started: Date() + 43200, finished: Date() + 43200))
        for _ in 1...2 { reminders.look(log, .unknown) }
        XCTAssertEqual(reminders.solved, ["Test/room"])
        XCTAssertEqual(reminders.notices, [])
        // From a version that didn't write down why.
        var old = try XCTUnwrap(s.home.activities("Test").last)
        old.diskFull = nil
        XCTAssertEqual(old.whyNoRoom(s.config), "there isn't enough room on this Mac")
    }

    /// A laptop that goes to work every day, with a disk that is nearly full.
    func testNoRoomEveryDay() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        try hourly(s)
        _ = try s.create()
        XCTAssertEqual(look(s.home), [])
        let disk = Repository.diskForTests
        defer { Repository.diskForTests = disk }
        Repository.diskForTests = (20_000_000_000, 250_000_000_000)
        var said: [Double] = []
        for day in 1...14 {
            s.unplug()
            try s.write("a", random(100_000))
            for hour in stride(from: 0.0, to: 9, by: 1) where !look(s.home, Double(day) + hour / 24).filter({ $0.kind == .room }).isEmpty { said.append(Double(day) + hour / 24) }
            s.plugIn()
            XCTAssertEqual(look(s.home, Double(day) + 0.5), [])
        }
        XCTAssertEqual(said, [1, 8])
        XCTAssertNil(s.home.activities("Test").last?.offline)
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
        // Nothing more about it being late on the same day. Without a schedule, which would try again.
        s.config.schedule = nil
        try s.home.save(s.config)
        XCTAssertEqual(look(s.home, 2.9) + look(s.home, 2.95), [])
        XCTAssertEqual(late(s.home, 3.1).map(\.message), [first[0].message], "the reason is in the log")

        XCTAssertEqual(solved, [])
        try good.write(to: URL(fileURLWithPath: info))
        try s.backup()
        XCTAssertEqual(look(s.home), [])
        XCTAssertEqual(solved, ["Test/failed", "Test/overdue"])
        XCTAssertEqual(fails(0, first[0].message).count, 1, "news again")
    }

    /// People edit the file with a text editor.
    func testMistakeInTheSettings() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        try hourly(s)
        _ = try s.create()
        let path = s.home.configPath("Test"), good = try String(contentsOfFile: path, encoding: .utf8)
        func change(_ from: String, _ to: String) throws -> [Notice] {
            XCTAssertTrue(good.contains(from), from)
            try good.replacingOccurrences(of: from, with: to).write(toFile: path, atomically: true, encoding: .utf8)
            defer { unlink(s.home.folder("Test") + "/reminders.json") }
            return look(s.home)
        }
        for (from, to, says) in [("\"keepDays\" : 30,", "\"keepDays\" : 30", "line "), ("\"keepDays\"", "\"keepdays\"", "“keepDays” is missing"), ("\"keepDays\" : 30", "\"keepDays\" : \"x\"", "“keepDays” has a wrong value"),
                                 ("\"hours\" : 1", "\"hours\" : \"x\"", "“schedule, hours” has a wrong value"), ("\"hours\",", "\"often\",", "“schedule, kind” has a wrong value"),
                                 ("\"name\" : \"Test\"", "\"name\" : \"Other\"", "“name” has to stay “Test”"), ("\"keepVersions\" : 10", "\"keepVersions\" : 0", "versions to keep aren't valid"), (good, "", "end of file")] {
            let n = try change(from, to)
            XCTAssertEqual(n.map(\.title), ["The settings of “Test” can't be read"], to)
            XCTAssertTrue(n.first?.message.contains(says) ?? false, "\(n)")
            XCTAssertFalse(n.first?.message.contains("Error") ?? true, "\(n)")
        }
        XCTAssertEqual(look(s.home).count, 1)
        XCTAssertEqual(look(s.home, 0.9), [])
        XCTAssertEqual(look(s.home, 1.1).count, 1, "once a day")
        XCTAssertEqual(solved, [])
        XCTAssertEqual(s.home.activities("Test").count, 0)
        try good.write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(look(s.home), [])
        XCTAssertEqual(solved, ["Test/settings"])
        XCTAssertEqual(s.home.activities("Test").count, 1)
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
        XCTAssertEqual(look(s.home, 0.1) + look(s.home, 0.9), [], "once a day")
        let next = look(s.home, 1)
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

    /// What a right-click on a failure can exclude, and what is excluded already.
    func testExcludableFailures() {
        var c = BackupConfig(name: "a", destination: "/b", sources: ["/s", "/t"], excludedPaths: ["/s/out", "/s/one.txt"], exclude: ["/Library/Caches/", "*.log"])
        func leftOut(_ paths: [String]) -> [String] { c.leftOut(of: paths.map { Failure(path: $0, isFolder: false, code: EPERM) }).sorted() }
        let out = ["/s/Library/Caches/x", "/s/a.log", "/s/one.txt", "/s/out/a/b", "/t/Library/Caches/x"]
        XCTAssertEqual(leftOut(out + ["/s", "/s/fine", "/s/outside", "/s/one.txt2", "/elsewhere/a.log", "/t/one.txt"]), out)
        XCTAssertEqual(c.excludableFolders(around: ["/s/a/b/c"]), ["/s/a/b", "/s/a"])
        XCTAssertEqual(c.excludableFolders(around: ["/s/a/b/c", "/s/a/bc/d"]), ["/s/a"], "only what all of them are in")
        XCTAssertEqual(c.excludableFolders(around: ["/s/x/out/a"]), ["/s/x/out", "/s/x"])
        for paths in [[], ["/s"], ["/s/a"], ["/s/a/b", "/t/a/b"], ["/s/out/a"], ["/elsewhere/a/b"]] { XCTAssertEqual(c.excludableFolders(around: paths), [], "\(paths)") }
        c.sources = ["/"]
        XCTAssertEqual(c.excludableFolders(around: ["/a/b/c"]), ["/a/b", "/a"])
    }

    /// The list of what couldn't be read is made from the text in the log.
    func testFailures() throws {
        let s = try Sandbox()
        for name in ["fine", "secret: 1", "folder/x"] { try s.write(name, name) }
        s.config.sources.append(s.root + "/not there")
        _ = try s.create()
        chmod(s.source + "/secret: 1", 0)
        chmod(s.source + "/folder", 0)
        defer { for name in ["secret: 1", "folder"] { chmod(s.source + "/" + name, 0o755) } }
        let warnings = try s.backup().warnings, (failures, others) = Failure.sorted(from: warnings)
        XCTAssertEqual(others, [])
        XCTAssertEqual(failures.map(\.path), [s.root + "/not there", s.source + "/folder", s.source + "/secret: 1"], "\(warnings)")
        XCTAssertEqual(failures.map(\.code), [ENOENT, EACCES, EACCES])
        XCTAssertEqual(failures.map(\.isFolder), [true, true, false])
        XCTAssertEqual(failures.map(\.isProtected), [false, false, false])
        XCTAssertEqual(Backup.notAllowed(failures, s.config), [s.source + "/folder", s.source + "/secret: 1"])

        let mail = "/Users/a/Library/Mail", disk = "/Users/a/disk"
        let more = Failure.sorted(from: [
            "Can't read attributes of \(mail): Permission denied", "Can't open folder \(mail): Operation not permitted", "Can't read attributes of \(mail): Permission denied",
            "/Users/a/x" + Backup.readsAgain, "Can't read /Users/a/x: something else", "Skipped \(disk): it is on another disk. Add it as a source to back it up",
            "Can't read \(s.source)/fine: Input/output error", "Can't read attributes of \(s.source)/fine: Operation not permitted", "Can't read attributes of \(s.source): Permission denied",
        ])
        XCTAssertEqual(more.others, ["Can't read /Users/a/x: something else"])
        XCTAssertEqual(Set(more.failures.map(\.path)), [mail, disk, s.source, s.source + "/fine", "/Users/a/x"])
        let changed = try XCTUnwrap(more.failures.first { $0.path == "/Users/a/x" })
        XCTAssertTrue(changed.isChanged && !changed.isOtherDisk && !changed.isProtected && !changed.isFolder && changed.reason == "Changed during the backup")
        let otherDisk = try XCTUnwrap(more.failures.first { $0.path == disk })
        XCTAssertTrue(otherDisk.isOtherDisk && !otherDisk.isChanged && !otherDisk.isProtected && otherDisk.isFolder && otherDisk.reason == "On another disk")
        XCTAssertEqual(otherDisk.explanation, "On another disk. Add it as a source to back it up")
        XCTAssertEqual(Backup.notAllowed([Failure(path: s.source + "/fine", isFolder: false, code: nil), otherDisk], s.config), [], "it can be read")
        XCTAssertEqual(["fine", "secret: 1", "folder", "not there"].map { Failure.canRead(s.source + "/" + $0) }, [true, false, false, false])
        symlink("nowhere", s.source + "/link")
        XCTAssertTrue(Failure.canRead(s.source + "/link") && Failure.canRead(s.source))
        let one = try XCTUnwrap(more.failures.first { $0.path == mail })
        XCTAssertTrue(one.isFolder && one.isProtected && one.reason == "Protected by macOS", "that it can't be opened says more")
        XCTAssertEqual(more.failures.first { $0.path == s.source + "/fine" }?.reason, "Input/output error")
        XCTAssertEqual(more.failures.first { $0.path == s.source }?.isFolder, true)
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

    /// A program that makes a file with another name every hour, which only it can read.
    func testNewWarningsEveryHour() throws {
        let s = try Sandbox()
        _ = try s.create()
        var known: Set<String> = [], heard: [Double: String] = [:]
        func backup(_ hours: Double, _ warnings: String...) {
            var r = Reminders(s.home, s.config, now: Date(timeIntervalSince1970: 1_800_000_000 + hours * 3600))
            r.done(warnings, known: known)
            r.save()
            known.formUnion(warnings)
            for n in r.notices { heard[hours] = n.message }
        }
        for hour in 0..<48 { backup(Double(hour), "Can't open /new\(hour)", hour >= 5 ? "Can't open /stays" : "Can't open /first") }
        XCTAssertEqual(heard.keys.sorted(), [0, 23, 46])
        XCTAssertEqual(heard[23], "Can't open /new23\nAnd 1 more. See the Log.", "with what came up at 5")
        XCTAssertEqual(heard[46], "Can't open /new46")

        // It couldn't be read once, and not again until after the next notice. That is still news.
        heard = [:]
        backup(100, "Can't open /a")
        backup(101, "Can't open /b")
        backup(124, "Can't open /c")
        backup(150, "Can't open /a", "Can't open /b", "Can't open /c")
        XCTAssertEqual(heard, [100: "Can't open /a", 124: "Can't open /c", 150: "Can't open /b"])
        // Every day at about the same time.
        heard = [:]
        for day in 0..<5 { backup(200 + 24 * Double(day) - (day % 2 == 0 ? 0 : 0.1), "Can't open /day\(day)") }
        XCTAssertEqual(heard.count, 5)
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
        // As if this Mac made a backup then. The log has the real time.
        func others(_ days: Double) -> [Notice] {
            s.home.add(Activity(started: Date() + days * 86400, finished: Date() + days * 86400), to: "Test")
            return look(s.home, days + 0.001).filter { $0.kind == .other }
        }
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

    /// Backups by hand, and a computer that never finished its first one.
    func testOtherComputersWithoutASchedule() throws {
        let s = try Sandbox(), b = try SharingTests.Machine("b", s), c = try SharingTests.Machine("c", s), d = try SharingTests.Machine("d", s)
        try s.write("a", "a")
        _ = try s.create()
        try s.backup()
        for (m, size) in [(b, 10), (c, 3_000_000), (d, 10)] {
            for i in 0..<30 { try m.write("d\(i)/x", random(size)) }
            _ = try Repository.connect(to: m.destination, password: s.password, as: .new(sources: [m.source]), home: m.home)
        }
        try b.backup()
        // One got halfway, and the other was stopped right away.
        for m in [c, d] {
            let repo = try m.open()
            (repo.commitBytes, repo.failAfterBytes) = (10_000_000, 70_000_000)
            XCTAssertThrowsError(try Backup.run(repo, cancelled: { m.source == d.source }))
            repo.endWriting()
        }

        // They stopped then. This Mac goes on for days, without a schedule.
        func backUp(_ days: Double) { s.home.add(Activity(started: Date() + days * 86400, finished: Date() + days * 86400), to: "Test") }
        func others(_ days: Double) -> [String] { look(s.home, days).filter { $0.kind == .other }.map(\.title) }
        try s.backup()
        XCTAssertEqual(try s.open().othersLastRun().map { "\($0.computer.name) \($0.isComplete)" }.sorted(), ["b true", "c false", "d false"])
        XCTAssertEqual(others(0.01), [])
        XCTAssertEqual(others(20) + others(20.1), [], "they may have made some since then, but this Mac hasn't looked")
        backUp(6)
        XCTAssertEqual(others(20.2), [])
        backUp(8.1)
        XCTAssertEqual(others(20.3).sorted(), ["“b” hasn't been backed up for 8 days", "“c” hasn't finished its first backup in 8 days", "“d” hasn't finished its first backup in 8 days"])
        backUp(9)
        XCTAssertEqual(others(20.4), [])

        // Cheap: nothing is opened when nothing changed.
        var asked = 0
        func ask(_ days: Double) {
            var r = Reminders(s.home, s.config, now: Date())
            r.look(at: { asked += 1; return [] }, asOf: Date(timeIntervalSince1970: days))
            r.save()
        }
        for days in [1.0, 1, 1, 2, 2] { ask(days) }
        XCTAssertEqual(asked, 2)

        var config = s.config
        config.remindDays = 0
        XCTAssertEqual([false, true].map(config.needsAgent), [false, true])
        config.watchOthers = false
        XCTAssertEqual([false, true].map(config.needsAgent), [false, false])
    }
}
