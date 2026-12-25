import XCTest
@testable import TurnBackTimeCore

/// Backing up while the drive isn't there, and copying that to the drive later.
final class WaitingTests: XCTestCase {
    /// All versions of all files with their contents, in a way that doesn't depend on ids.
    static func versions(_ s: Sandbox, readable: Bool = true) throws -> [String: Data] {
        let repo = try s.open()
        try repo.openShare()
        var result: [String: Data] = [:]
        for v in try repo.catalog.versions(where: "kind=1 AND created_run IN (SELECT id FROM runs WHERE computer=1)", []) {
            var data = Data()
            if readable { for c in v.chunks { data += try repo.reader.contents(of: repo.catalog.object(c)) } }
            result["\(try repo.path(of: v.node)) \(v.size) \(v.modified) \(v.changed) \(v.endedRun == nil ? "current" : "old")"] = data
        }
        return result
    }

    private func modified(_ folder: String) throws -> [String: String] { try Sandbox.snapshot(folder) }

    /// As if from another Mac that uses the same backup.
    private func elsewhere(_ s: Sandbox, _ body: (Home) throws -> Void) throws {
        let home = Home(path: s.root + "/home2")
        if !Disk.exists(home.path) { _ = try Repository.connect(to: s.destination, password: s.password, as: .new(sources: [s.source]), home: home) }
        try body(home)
    }

    func testWithoutTheDrive() throws {
        let s = try Sandbox()
        try s.write("a", "one")
        try s.write("folder/same", "same")
        try s.write("gone", "gone")
        let start = random(20 << 20)  // macOS fills holes under 16 MB
        try s.write("big", start)
        _ = try s.create()
        XCTAssertFalse(try s.backup().offline)
        XCTAssertFalse(try Disk.exists(s.open().waitingFolder))

        s.unplug()
        let before = try modified(s.root + "/unplugged")
        try s.write("a", "two")
        try s.backup()
        try s.write("a", "three")
        try s.write("new/b", random(300_000))
        try s.write("moved", "gone")  // the share has this content already
        try s.delete("gone")
        let end = random(100_000)
        try s.write("big", start.prefix(16 << 20) + end)
        let report = try s.backup()
        XCTAssertTrue(report.offline)
        XCTAssertEqual([report.newFiles, report.changedFiles, report.removedFiles], [2, 2, 1])
        XCTAssertEqual(report.warnings, [])
        XCTAssertEqual(try modified(s.root + "/unplugged"), before, "nothing was written there")

        let repo = try s.open()
        XCTAssertGreaterThan(try repo.waitingBytes(), 400_000)
        XCTAssertLessThan(try repo.waitingBytes(), 1_000_000, "the unchanged part of the large file isn't copied again")
        let file = try Disk.status(repo.waitingFolder + "/data-0001")
        XCTAssertLessThan(Int64(file.st_blocks) * 512, file.st_size - (16 << 20), "a hole for what is on the share")
        let summary = try repo.summary()
        XCTAssertNotNil(summary.waitingSince)
        XCTAssertEqual(summary.waiting, try repo.waitingBytes())

        // What was backed up without the drive can be restored without it, also when part of it
        // was on the share already.
        XCTAssertEqual(try repo.versions(of: s.source + "/a").map(\.isOnThisMac), [true, true, false])
        XCTAssertEqual(try repo.versions(of: s.source + "/big").map(\.isOnThisMac), [true, false])
        for name in ["a", "new/b", "big", "moved"] {
            let (path, r) = try s.restore(name)
            XCTAssertEqual(r.failures + r.notes, [], name)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), try Data(contentsOf: URL(fileURLWithPath: s.source + "/" + name)), name)
        }
        let a = try repo.versions(of: s.source + "/a")
        XCTAssertEqual(try String(contentsOfFile: s.restore("a", .version(a[1].id)).0, encoding: .utf8), "two")
        XCTAssertThrowsError(try s.restore("a", .version(a[2].id))) {
            XCTAssertTrue("\($0)".contains("2 other versions of it can be restored from this Mac"), "\($0)")
        }
        XCTAssertThrowsError(try s.restore("folder")) { XCTAssertTrue("\($0)".contains("drive is needed"), "\($0)") }
        let (all, partly) = try s.restore()
        XCTAssertEqual(partly.restored, 4)
        XCTAssertEqual(partly.failures.count, 1)
        XCTAssertTrue(partly.failures[0].contains("folder/same: this is only on the backup drive"), "\(partly.failures)")
        XCTAssertFalse(Disk.exists(all + "/folder/same"))
        XCTAssertThrowsError(try repo.cleanup())
        XCTAssertThrowsError(try repo.verify())

        // Back again. A check before copying already covers what waits.
        s.plugIn()
        XCTAssertEqual(try s.open().verify().problems, [])
        XCTAssertTrue(try s.open().waitingBytes() > 0)
        try s.assertRestores()
        let expected = try Self.versions(s)
        var steps: [Int64] = []
        let after = try Backup.run(s.open(), progress: { steps.append($0.copied) })
        XCTAssertFalse(after.offline)
        XCTAssertGreaterThan(steps.max() ?? 0, 400_000)
        XCTAssertEqual(after.newFiles + after.changedFiles + after.removedFiles, 0)
        XCTAssertFalse(try Disk.exists(s.open().waitingFolder))
        XCTAssertEqual(try s.open().waitingBytes(), 0)
        XCTAssertNil(try s.open().summary().waitingSince)
        XCTAssertEqual(try s.open().verify().problems, [])
        XCTAssertEqual(try Self.versions(s), expected)

        // Another Mac sees all of it, from the lists alone.
        try FileManager.default.removeItem(atPath: s.home.path)
        unlink(s.destination + "/catalog")
        _ = try s.connect()
        XCTAssertEqual(try Self.versions(s), expected)
        try s.assertRestores()
    }

    /// The drive has the same attributes already, of something else.
    func testAttributesWithoutTheDrive() throws {
        let s = try Sandbox()
        func add(_ name: String) throws {
            try s.write(name + "/file", name)
            XCTAssertEqual(symlink("file", s.source + "/\(name)/link"), 0)
            _ = try Sandbox.shell("/bin/chmod", "+a", "everyone deny delete", s.source + "/" + name)
            XCTAssertEqual(setxattr(s.source + "/\(name)/link", "test", "link", 4, 0, XATTR_NOFOLLOW), 0)
        }
        try add("one")
        _ = try s.create()
        try s.backup()
        s.unplug()
        try add("two")
        XCTAssertTrue(try s.backup().offline)
        func restoresTwo(_ message: String) throws {
            let (path, r) = try s.restore("two")
            XCTAssertEqual(r.failures + r.notes, [], message)
            XCTAssertEqual(try Sandbox.snapshot(path), try Sandbox.snapshot(s.source + "/two"), message)
        }
        try restoresTwo("without the drive")
        s.plugIn()
        try s.backup()
        try restoresTwo("with the drive")
        XCTAssertFalse(try Disk.exists(s.open().waitingFolder))
        try s.assertRestores()
        XCTAssertEqual(try s.open().verify().problems, [])
    }

    /// Just after the network is gone, macOS still knows the folders on the drive, but nothing can be read.
    func testDriveThatDoesNotAnswer() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        _ = try s.create()
        _ = try s.backup()
        let repo = try s.open()
        for code in [ETIMEDOUT, ENOTCONN, ENXIO, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, EIO, ESTALE] {
            XCTAssertTrue(repo.isAway(BackupError("", code: code)), "\(code)")
        }
        // The drive did answer: waiting doesn't solve these.
        for code in [ENOENT, EACCES, EPERM, EAUTH] { XCTAssertFalse(repo.isAway(BackupError("", code: code)), "\(code)") }
        XCTAssertFalse(repo.isAway(PasswordNeeded()))

        let file = s.destination + "/repository.json"
        rename(file, file + ".away")
        XCTAssertThrowsError(try s.backup()) { XCTAssertTrue("\($0)".hasPrefix("Can't find the backup at"), "\($0)") }
        rename(file + ".away", file)
        // Some servers don't let it be undone.
        guard !s.isOnRealShare else { return XCTAssertFalse(try s.backup().offline) }
        chmod(file, 0)
        XCTAssertThrowsError(try s.backup()) { XCTAssertTrue("\($0)".hasSuffix("Permission denied"), "\($0)") }
        chmod(file, 0o600)
        XCTAssertFalse(try s.backup().offline)
    }

    /// The drive goes away after its first file was read, which macOS can also have remembered.
    func testDriveGoneBeforeLocking() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        _ = try s.create()
        try s.backup()
        try s.write("a", "b")
        let repo = try s.open()
        repo.openedShare = { s.unplug() }
        XCTAssertTrue(try Backup.run(repo).offline)
        XCTAssertGreaterThan(try s.open().waitingBytes(), 0)
        s.plugIn()
        XCTAssertFalse(try s.backup().offline)
        // A cleanup can't do without the drive.
        let cleaning = try s.open()
        cleaning.openedShare = { s.unplug() }
        XCTAssertThrowsError(try cleaning.cleanup())
        s.plugIn()
        try s.assertRestores()

        // When somebody else is busy, the drive is there, or was just now.
        for isHere in [false, true] {
            var other = try s.open()
            if !isHere { try elsewhere(s) { other = try Repository(named: "Test", home: $0) } }
            try other.openShare()
            try other.lock()
            try s.write("a", "c \(isHere)")
            XCTAssertThrowsError(try s.backup()) { XCTAssertTrue(isHere ? $0 is Repository.BusyHere : $0 is Repository.Busy, "\($0)") }
            XCTAssertEqual(try s.open().waitingBytes(), 0)
            XCTAssertFalse(try Disk.exists(s.open().waitingFolder))
            other.unlock()
        }
        XCTAssertFalse(try s.backup().offline)
        try s.assertRestores()
    }

    /// The folder that the drive was mounted on can stay when it is gone, and not only in /Volumes.
    func testFolderOfTheDriveStaysBehind() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        _ = try s.create()
        try s.backup()
        let file = s.home.folder("Test") + "/mount-point", real = try XCTUnwrap(Disk.mountPoint(of: s.destination))
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), real)
        func assertAway(_ isAway: Bool, _ message: String) throws {
            try s.write("a", message)
            if isAway { return XCTAssertTrue(try s.backup().offline, message) }
            XCTAssertThrowsError(try s.backup(), message) { XCTAssertTrue("\($0)".hasPrefix("Can't find the backup at"), "\($0)") }
        }
        // A folder without a backup in it, on the same disk as before: that isn't a drive that went away.
        s.unplug()
        try FileManager.default.createDirectory(atPath: s.share, withIntermediateDirectories: false)
        try assertAway(false, "local")
        // As if a drive was mounted there, or somewhere else before the backup was moved.
        try Data(s.share.utf8).write(to: URL(fileURLWithPath: file))
        try assertAway(true, "mounted")
        for other in [s.share + "-2", s.share + "/Test.turnbacktime", "/", s.root + "/elsewhere"] {
            try Data(other.utf8).write(to: URL(fileURLWithPath: file))
            try assertAway(false, other)
        }
        rmdir(s.share)
        s.plugIn()
        XCTAssertFalse(try s.backup().offline)
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), real)
        // From an older version.
        unlink(file)
        XCTAssertFalse(try s.backup().offline)
        try s.assertRestores()
    }

    func testFirstBackupNeedsTheDrive() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        _ = try s.create()
        s.unplug()
        XCTAssertThrowsError(try s.backup())
        s.plugIn()
        try s.backup()
        s.unplug()
        s.config.offline = false
        XCTAssertThrowsError(try s.backup())
        s.config.offline = true
        XCTAssertTrue(try s.backup().offline)
    }

    /// The key isn't in the Keychain, and the drive isn't there.
    func testPasswordWithoutTheDrive() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        _ = try s.create()
        try s.backup()
        s.unplug()
        try FileManager.default.removeItem(atPath: s.home.path + "/keys")
        XCTAssertThrowsError(try s.backup()) { XCTAssertTrue($0 is PasswordNeeded) }
        XCTAssertThrowsError(try s.open().enterPassword("wrong"))
        try s.open().enterPassword(s.password!)
        XCTAssertTrue(try s.backup().offline)
    }

    func testLimit() throws {
        let s = try Sandbox()
        try s.write("old", random(100_000))
        _ = try s.create()
        try s.backup()
        s.unplug()
        try s.write("old", random(500_000))
        try s.write("small", "small")
        try s.write("huge", random(900_000))
        let repo = try s.open()
        repo.roomForTests = 600_000
        let report = try Backup.run(repo)
        XCTAssertEqual(report.waitingFiles, 1)
        XCTAssertTrue([500_000, 900_000].contains(report.waitingFileBytes))
        XCTAssertEqual(report.warnings, [])
        XCTAssertEqual(report.removedFiles, 0)
        XCTAssertEqual(s.home.activities("Test").last?.waitingFiles, 1)
        XCTAssertTrue([["old"], ["huge"]].map { $0.map { s.source + "/" + $0 } }.contains(report.waitingPaths), "\(report.waitingPaths)")
        XCTAssertEqual(s.home.activities("Test").last?.waitingPaths, report.waitingPaths)
        XCTAssertEqual(s.home.activities("Test").last?.offline, true)
        // The log doesn't get a line for every one of them.
        for i in 0..<Activity.mostPaths { try s.write("more/\(i)", "more") }
        let full = try s.open()
        full.roomForTests = 0
        XCTAssertEqual(try Backup.run(full).waitingPaths.count, Activity.mostPaths + 1)
        XCTAssertEqual(s.home.activities("Test").last?.waitingFiles, Activity.mostPaths + 1)
        XCTAssertEqual(s.home.activities("Test").last?.waitingPaths?.count, Activity.mostPaths)
        s.plugIn()
        let after = try s.backup()
        XCTAssertEqual(after.newFiles + after.changedFiles, Activity.mostPaths + 1)
        XCTAssertNil(s.home.activities("Test").last?.waitingPaths)
        try s.assertRestores()

        // The real calculation: never more than the limit, and never the last 10% of the disk.
        let disk = Repository.diskForTests
        defer { Repository.diskForTests = disk }
        for (free, expected) in [(500, 9_900_000_000...10_000_000_000), (101, 1_000_000_000...1_000_000_000), (56, 0...0)] as [(Int64, ClosedRange<Int64>)] {
            Repository.diskForTests = (free * 1_000_000_000, 1_000_000_000_000)
            let room = try s.open().roomForWaiting()
            XCTAssertTrue(expected.contains(room), "\(free) GB free: \(room)")
        }
        Repository.diskForTests = nil  // the disk of this Mac, however full that is
        XCTAssertTrue((0...10_000_000_000).contains(try s.open().roomForWaiting()))
    }

    /// Copying is stopped at every kind of moment, and goes on after it.
    func testInterruptedCopying() throws {
        let s = try Sandbox()
        s.maxFileSize = 3 << 20
        try s.write("a", "a")
        _ = try s.create()
        try s.backup()
        s.unplug()
        for i in 0..<6 {
            try s.write("f\(i)", random(1_500_000))
            try s.write("a", "\(i)")
            try s.backup()
        }
        // Unfinished work without the drive isn't copied.
        try s.write("more", random(20_000_000))
        let broken = try s.open()
        broken.failAfterBytes = 9_000_000
        XCTAssertThrowsError(try Backup.run(broken))
        broken.endWriting()
        try s.delete("more")
        s.plugIn()
        let expected = try Self.versions(s)
        XCTAssertEqual(expected.count, 13)

        for limit in stride(from: Int64(0), to: 9_000_000, by: 800_000) {
            let repo = try s.open()
            repo.failAfterCopying = limit
            _ = try? Backup.run(repo)
            repo.endWriting()
            if try s.open().waitingBytes() > 0 { XCTAssertEqual(try Self.versions(s), expected, "after \(limit)") }
        }
        XCTAssertEqual(try s.open().waitingBytes(), 0, "every try gets further")
        try s.backup()
        XCTAssertEqual(try Self.versions(s), expected)
        XCTAssertEqual(try s.open().verify().problems, [])

        // Stopped after copying, but before that was written down.
        s.unplug()
        for i in 6..<9 { try s.write("f\(i)", random(1_500_000)); try s.backup() }
        s.plugIn()
        for left in (0..<3).reversed() {
            let waiting = try s.open().waitingBytes(), repo = try s.open()
            repo.failBeforeForgettingCopied = true
            XCTAssertThrowsError(try Backup.run(repo))
            repo.endWriting()
            XCTAssertEqual(try s.open().waitingBytes(), waiting - (left == 2 ? 0 : waiting / Int64(left + 2)), accuracy: 20_000)
        }
        // Copied, but not well. Nothing here is deleted before that is put right.
        let base = try s.open().catalog.base()!
        let copied = s.destination + "/" + DataFile.name(base.end.file), next = s.destination + "/" + DataFile.name(base.end.file + 1)
        if Disk.exists(next) { try s.damage(next, at: 5000) } else { try s.damage(copied, at: base.end.offset + 5000) }
        try s.backup()
        XCTAssertEqual(try s.open().verify().problems, [])
        XCTAssertEqual(try s.open().waitingBytes(), 0)
        try s.assertRestores()

        var stop = false
        s.unplug()
        try s.write("last", random(12_000_000))
        try s.backup()
        s.plugIn()
        XCTAssertThrowsError(try Backup.run(s.open(), cancelled: { stop }, progress: { stop = $0.copied > 0 })) { XCTAssertTrue($0 is Cancelled) }
        XCTAssertGreaterThan(try s.open().waitingBytes(), 0)
        try s.backup()
        try s.assertRestores()
    }

    func testDriveChangedInTheMeantime() throws {
        for (round, cleanup) in [false, true, false, true].enumerated() {
            let s = try Sandbox()
            try s.write("a", "1")
            try s.write("both", "start")
            try s.write("deleted", "deleted")
            try s.write("big", random(9 << 20))
            _ = try s.create()
            try s.backup()
            try elsewhere(s) { _ in }

            s.unplug()
            try s.write("a", "2"); try s.write("both", "here"); try s.backup()
            try s.write("a", "3"); try s.write("only", random(200_000)); try s.delete("deleted"); try s.backup()
            let here = Set(try versionsHere(s))
            // The other Mac has the same folders, with other things in them.
            rename(s.source, s.root + "/mine")
            try Sandbox.shell("/bin/cp", "-Rp", s.root + "/mine", s.source)
            try s.write("both", "there")
            try s.write("theirs", "theirs")
            try s.delete("only")
            s.plugIn()
            try elsewhere(s) { home in
                _ = try Backup.run(Repository(s.config, home: home))
                if cleanup { _ = try Repository(s.config, home: home).cleanup(minimumWaste: 0, now: Date() + 400 * 86400) }
            }
            try FileManager.default.removeItem(atPath: s.source)
            rename(s.root + "/mine", s.source)

            if round >= 2 {  // interrupted at the worst moments
                for step in 0..<3 {
                    let repo = try s.open()
                    if step == 0 { repo.failAfterBytes = 50_000 } else if step == 1 { repo.failBeforeLocalCommit = true } else { repo.failAfterMerging = true }
                    XCTAssertThrowsError(try Backup.run(repo), "step \(step)")
                    repo.endWriting()
                    s.unplug()
                    XCTAssertEqual(Set(try versionsHere(s)), here, "nothing changed, step \(step)")
                    XCTAssertTrue(try s.backup().offline, "step \(step)")
                    s.plugIn()
                }
            }
            let report = try s.backup()
            XCTAssertEqual(report.warnings, [])
            XCTAssertFalse(try Disk.exists(s.open().waitingFolder))
            let after = try versionsHere(s)
            XCTAssertEqual(Set(after).count, after.count, "nothing twice")
            XCTAssertTrue(here.subtracting(cleanup ? here.filter { $0.hasSuffix("1") || $0.contains("start") || $0.contains("deleted") } : []).isSubset(of: after), "round \(round): \(here.subtracting(after)) in \(after)")
            XCTAssertFalse(after.contains { $0.hasSuffix("there") || $0.hasPrefix("theirs") }, "the other Mac's files are its own")
            XCTAssertEqual(try s.open().verify().problems, [])
            try s.assertRestores("round \(round)")
            let expected = try Self.versions(s)
            try elsewhere(s) { home in
                let other = try Repository(s.config, home: home)
                _ = try Backup.run(other)
                XCTAssertEqual(try other.verify().problems, [])
            }
            _ = try s.backup()
            XCTAssertEqual(try Self.versions(s), expected)
        }
    }

    /// Names and contents of all versions, for small files.
    private func versionsHere(_ s: Sandbox) throws -> [String] {
        let repo = try s.open()
        try repo.openForReading(onlyWaiting: false)
        return try repo.catalog.versions(where: "kind=1 AND created_run IN (SELECT id FROM runs WHERE computer=1)", []).map { v in
            let name = (try repo.path(of: v.node) as NSString).lastPathComponent
            guard v.size < 1000 else { return "\(name) \(v.size)" }
            let data = try? v.chunks.map { try repo.reader.contents(of: repo.catalog.object($0)) }.reduce(Data(), +)
            if let data { return "\(name) \(String(decoding: data, as: UTF8.self))" }
            return "\(name) \(["a": "1", "both": "start"][name] ?? "deleted")"
        }
    }

    /// The share has a commit that this Mac doesn't know about, because it crashed right then.
    func testCrashJustBeforeTheDriveGoesAway() throws {
        let s = try Sandbox()
        try s.write("a", "1")
        _ = try s.create()
        try s.backup()
        try s.write("a", "2")
        let repo = try s.open()
        repo.failBeforeLocalCommit = true
        XCTAssertThrowsError(try Backup.run(repo))
        repo.endWriting()
        s.unplug()
        unlink(s.root + "/unplugged/Test.turnbacktime/lock")
        try s.backup()
        try s.write("a", "3")
        try s.backup()
        s.plugIn()
        try s.backup()
        XCTAssertEqual(try versionsHere(s).sorted(), ["a 1", "a 2", "a 3"])
        XCTAssertEqual(try s.open().verify().problems, [])
        try s.assertRestores()
    }

    func testDamagedWaitingData() throws {
        let s = try Sandbox()
        try s.write("a", "1")
        _ = try s.create()
        try s.backup()
        s.unplug()
        try s.write("a", "2"); try s.write("b", random(50_000)); try s.backup()
        try s.write("a", "3"); try s.backup()
        s.plugIn()
        let repo = try s.open()
        let b = try repo.catalog.versions(where: "kind=1 AND size=50000", [])[0]
        let place = try repo.catalog.object(b.chunks[0]).location
        // The contents of one file: the rest is still copied and good.
        try s.damage(repo.waitingFolder + "/data-0001", at: place.offset + 1000)
        // And a list, so that the commits can't be copied as they are.
        let commit = try repo.catalog.head().commit
        try s.damage(repo.waitingFolder + "/data-0001", at: commit.offset + 70)
        let after = try s.backup()
        XCTAssertEqual(after.warnings, ["1 version that was made without the drive couldn't be added to the backup, because part of the data is gone"])
        XCTAssertEqual(after.newFiles, 1, "b is backed up again")
        XCTAssertEqual(try versionsHere(s).sorted(), ["a 1", "a 2", "a 3", "b 50000"])
        XCTAssertEqual(try s.open().verify().problems, [])
        try s.assertRestores()

        // Everything that was waiting is gone.
        s.unplug()
        try s.write("a", "4"); try s.backup()
        s.plugIn()
        try FileManager.default.removeItem(atPath: s.open().waitingFolder)
        XCTAssertThrowsError(try s.backup()) { XCTAssertTrue("\($0)".contains("rebuild"), "\($0)") }
        try s.open().rebuild()
        try s.backup()
        try s.assertRestores()
    }

    /// Random changes with a drive that comes and goes, crashes, and another Mac.
    func testRandomDrive() throws {
        rounds(6) { round in
            let s = try Sandbox()
            s.maxFileSize = 2 << 20
            try s.write("first", "first")
            _ = try s.create()
            try s.backup()
            try self.elsewhere(s) { _ in }
            var contents: [String: Data] = [:], isAway = false, theirs = 0
            func remember() throws {
                for (key, data) in try Self.versions(s) {
                    if let known = contents[key] { XCTAssertEqual(known, data, key) }
                    contents[key] = data
                }
            }
            for step in 0..<40 {
                for _ in 0..<Int.random(in: 0...5) {
                    let name = ["", "d/", "d/e/"].randomElement()! + "f\(Int.random(in: 0..<8))"
                    switch Int.random(in: 0..<10) {
                    case 0..<7: try? s.write(name, random(Int.random(in: 0...400_000)))
                    case 7: try? s.write(name, "repeated")
                    case 8: try? s.delete(name)
                    default: rename(s.source + "/" + name, s.source + "/f\(Int.random(in: 0..<8))")
                    }
                }
                let label = "round \(round) step \(step)"
                if Int.random(in: 0..<4) == 0 {
                    let repo = try s.open()
                    repo.commitBytes = 300_000
                    switch Int.random(in: 0..<5) {
                    case 0: repo.failBeforeLocalCommit = true
                    case 1: repo.failAfterCopying = Int64.random(in: 0...1_500_000)
                    case 2: repo.failBeforeForgettingCopied = true
                    case 3: repo.failAfterMerging = true
                    default: repo.failAfterBytes = Int64.random(in: 0...1_000_000)
                    }
                    _ = try? Backup.run(repo)
                    repo.endWriting()
                }
                if Bool.random() {
                    if isAway { s.plugIn() } else { s.unplug() }
                    isAway.toggle()
                }
                if !isAway, Int.random(in: 0..<6) == 0 {
                    // Another Mac adds something of its own, in a folder this one doesn't have.
                    theirs += 1
                    try self.elsewhere(s) { home in
                        let folder = s.root + "/other"
                        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                        try random(100_000).write(to: URL(fileURLWithPath: folder + "/f\(theirs)"))
                        var config = s.config
                        config.sources = [s.source, folder]
                        _ = try Backup.run(Repository(config, home: home))
                    }
                }
                do {
                    let r = try s.backup()
                    XCTAssertEqual(r.offline, isAway, label)
                    XCTAssertEqual(r.warnings, [], label)
                } catch {
                    XCTFail("\(label): \(error)")
                    continue
                }
                if !isAway {
                    XCTAssertEqual(try s.open().waitingBytes(), 0, label)
                    try remember()
                    XCTAssertEqual(try s.open().verify().problems, [], label)
                    try s.assertRestores(label)
                } else {
                    // Everything new since the drive went away can be restored now.
                    let repo = try s.open()
                    let since = SQLValue.int(try repo.catalog.meta("share_run")!)
                    try repo.openForReading(onlyWaiting: true)
                    for v in try repo.catalog.versions(where: "kind=1 AND created_run>?", [since]) {
                        XCTAssertTrue(try repo.isOnThisMac(v, repo.reader), label)
                    }
                }
            }
        }
    }
}
