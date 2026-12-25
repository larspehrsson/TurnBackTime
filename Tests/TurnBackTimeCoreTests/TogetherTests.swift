import XCTest
@testable import TurnBackTimeCore

/// What locking, merging, restoring and the schedule do to each other.
final class TogetherTests: XCTestCase {
    typealias Machine = SharingTests.Machine

    private func pair() throws -> (Sandbox, Machine, Machine) {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        try a.write("f", "one"); try b.write("f", "of b")
        try a.create(); try a.backup(); try b.join(); try b.backup(); try a.backup()
        return (s, a, b)
    }

    /// A folder is being restored while the drive comes back and another process merges what waited.
    func testRestoreDuringAMerge() throws {
        for moment in 1...3 {
            let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s); defer { withExtendedLifetime(s) {} }
            try a.write("f0", "first"); try a.create(); try a.backup()
            try b.join()
            for i in 0..<4 { try b.write("x", random(1_500_000)); try b.backup(); try a.write("shared\(i)", random(300_000)); try a.backup() }
            a.isAway = true
            for i in 0..<8 { try a.write("waits\(i)", random(1_500_000)) }
            try a.write("f0", "second"); try a.backup()
            a.isAway = false
            // Everything of a gets another place.
            try b.write("x", "small"); try b.backup()
            let before = Set(try s.dataFiles())
            var c = try b.home.load("Test"); c.keepVersions = 1; c.keepDeletedDays = 1; try b.home.save(c)
            _ = try b.open().cleanup(minimumWaste: 0, now: Date() + 40 * 86400)
            XCTAssertFalse(before.isSubset(of: try s.dataFiles()))

            let paused = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
            let merging = try a.open()
            var count = 0, isPaused = false
            merging.lookedAtLock = {
                guard merging.isMoved, !isPaused else { return }
                count += 1
                if count == moment { isPaused = true; paused.signal(); go.wait() }
            }
            let to = s.root + "/to"
            var started = false
            let r = try Restore.run(a.open(), path: a.source, to: to) { _ in
                guard !started else { return }
                started = true
                Thread.detachNewThread {
                    XCTAssertEqual(try? Backup.run(merging).warnings, [])
                    if !isPaused { paused.signal() }
                    done.signal()
                }
                paused.wait()
            }
            XCTAssertEqual([r.restored, r.failures.count], [13, 0])
            go.signal(); done.wait()
            if !isPaused { break }
        }
    }

    /// A cleanup elsewhere deletes a data file that has only lists, while something waits here.
    func testCheckingWhenAFileWithOnlyListsIsGone() throws {
        let s = try Sandbox(); defer { withExtendedLifetime(s) {} }
        let a = try Machine("a", s), b = try Machine("b", s)
        try a.write("one", random(300_000)); try a.create(); try a.backup()
        try b.write("two", random(300_000)); try b.join(); try b.backup()
        let r = try a.open()
        try r.beginWriting { _ in }
        try r.writer!.startNewFile()
        try r.commit(run: nil)  // lists without contents
        try r.writer!.startNewFile()
        try r.commit(run: nil)
        r.endWriting()
        try a.write("live", random(300_000)); try a.backup()
        try b.open().lookForNew()
        b.isAway = true
        try b.write("three", random(100_000)); try b.backup()
        b.isAway = false
        _ = try a.open().cleanup(minimumWaste: 0)
        XCTAssertThrowsError(try b.open().verify()) { XCTAssertTrue($0 is Repository.BehindTheShare, "\($0)") }
        try b.backup()
        XCTAssertEqual(try b.open().verify().problems, [])
    }

    /// The drive goes away while everything is checked. Nothing is damaged then.
    func testCheckingWhenTheDriveGoesAway() throws {
        let s = try Sandbox(); defer { withExtendedLifetime(s) {} }
        let a = try Machine("a", s)
        for i in 0..<20 { try a.write("f\(i)", random(20_000)) }
        try a.create(); try a.open().maxFileSize = 1
        let r = try a.open()
        r.maxFileSize = 50_000
        _ = try Backup.run(r)
        for repairing in [false, true] {
            a.isAway = false
            XCTAssertThrowsError(try a.open().verify(repairing: repairing) { _ in } progress: { if $0.checked == 5 { a.isAway = true } })
        }
    }

    /// Deleting the backup stopped halfway, and nothing waits on this Mac.
    func testDeletingAgainWithNothingWaiting() throws {
        for isShared in [false, true] {
            for gone in ["data-0001", "data-0003", "all"] {
                let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
                try a.create()
                for _ in 0..<3 { try a.write("f", random(1_800_000)); let r = try a.open(); r.maxFileSize = 1_000_000; _ = try Backup.run(r) }
                if isShared { try b.join(); try b.backup() }
                let files = try s.dataFiles()
                XCTAssertGreaterThan(files.count, 2)
                for name in files where gone == "all" || name == gone || (gone == "data-0003" && name > gone) { unlink(s.destination + "/" + name) }
                // Somebody else can have joined, and what says so is gone.
                if gone != "data-0001" { XCTAssertThrowsError(try a.open().deleteEverything(), gone); XCTAssertTrue(Disk.exists(s.destination)) }
                XCTAssertEqual(try a.open().deleteEverything(alsoOfOthers: true), [], gone)
                XCTAssertFalse(Disk.exists(s.destination), gone)
            }
        }
    }

    /// Without the drive, a problem of this Mac isn't that the drive is away. That would keep it quiet.
    func testAProblemOfThisMacWhileTheDriveIsAway() throws {
        let (s, a, _) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        try a.write("f", "two"); try a.backup()
        let folder = try a.open().waitingFolder
        chmod(folder, 0o500)
        defer { chmod(folder, 0o700) }
        for name in try Disk.list(folder) { chmod(folder + "/" + name, 0o400) }
        try a.write("f", "three")
        XCTAssertThrowsError(try a.backup())
        let last = try XCTUnwrap(a.home.activities("Test").last)
        XCTAssertNotNil(last.error)
        XCTAssertNil(last.cause, last.error ?? "")
    }

    /// What a cleanup couldn't add to the backup is in the log, also when the cleanup itself fails after that.
    func testWarningsOfACleanupThatFails() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        try a.write("f", random(5000)); try a.backup()
        a.isAway = false
        try b.write("f", "b"); try b.backup()
        let repo = try a.open(), v = try repo.catalog.versions(where: "node=? ORDER BY id DESC", [.int(repo.find(a.source + "/f").node)])[0], o = try repo.catalog.object(v.chunks[0])
        try s.damage(repo.waitingFolder + "/" + DataFile.name(o.location.file), at: o.location.offset + 200)
        Repository.clockAheadForTests = 1000 * 86400
        defer { Repository.clockAheadForTests = 0 }
        XCTAssertThrowsError(try a.open().cleanup()) { XCTAssertTrue("\($0)".hasPrefix("Nothing was deleted"), "\($0)") }
        let last = try XCTUnwrap(a.home.cleanups("Test").last)
        XCTAssertTrue(last.warnings.count == 1 && last.warnings[0].hasPrefix("1 version that was made without the drive couldn't be added"), "\(last.warnings)")
    }

    /// A Mac that is going to replace another one isn't that one before the share says so.
    func testReplacingWithoutTheDrive() throws {
        let (s, a, _) = try pair(); defer { withExtendedLifetime(s) {} }
        let c = try Machine("c", s)
        try c.join(.continuing(1))
        c.isAway = true
        try c.write("f", "of c")
        XCTAssertThrowsError(try c.backup())
        XCTAssertNil(try c.open().catalog.base())
        XCTAssertFalse(Repository.isWaiting(try c.home.load("Test"), c.home))
        try a.write("f", "two"); try a.backup()
        c.isAway = false
        try c.backup()
        XCTAssertEqual(try c.open().currentPlace()?.id, 1)
        XCTAssertThrowsError(try a.backup()) { XCTAssertTrue("\($0)".hasPrefix("Another Mac took over"), "\($0)") }
        XCTAssertEqual(try c.open().verify().problems, [])
    }

    private func sleeper(_ m: Machine, expires: TimeInterval = 900, maxFileSize: Int64 = 1 << 30) throws -> Repository {
        let r = try m.open()
        (r.lockExpires, r.lockBeat, r.maxFileSize) = (expires, 1000, maxFileSize)
        return r
    }

    private func append(_ count: Int, _ r: Repository) throws {
        let content = random(count), (header, payload) = try r.cipher.pack(.object, content, hash: r.cipher.hash(content))
        _ = try r.writer!.append(header, payload)
        try r.writer!.flush()
    }

    /// A computer that took over and saved nothing deletes its new file. When it was asleep, an older version
    /// of this program, which only sees that there is no lock, can have made one with the same number.
    func testItsNewFileBelongsToAnotherOne() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        let c = try Machine("c", s); try c.join(); try c.backup(); try a.backup()
        let gone = try sleeper(c); try gone.beginWriting { _ in }
        let asleep = try sleeper(a, expires: 0), before = Set(try s.dataFiles())
        try asleep.beginWriting { _ in }
        XCTAssertTrue(asleep.tookOver)
        try append(300_000, asleep)
        let new = Set(try s.dataFiles()).subtracting(before)
        XCTAssertEqual(new.count, 1)
        unlink(s.destination + "/lock")
        for i in 0..<3 { try b.write("big\(i)", random(1_500_000)) }
        _ = try Backup.run(sleeper(b, maxFileSize: 1_000_000))
        XCTAssertTrue(new.isSubset(of: try s.dataFiles()))
        asleep.endWriting(); gone.endWriting()
        XCTAssertTrue(new.isSubset(of: try s.dataFiles()), "that is the other one's now")
        XCTAssertEqual(try b.open().verify().problems, [])
        try b.assertRestores()
    }

    /// Copying stopped after the first of two backups had arrived. Then another computer began to write after
    /// that, and fell asleep. What is copied next has to stay out of its way.
    func testTakingOverAfterCopyingAPart() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        for i in 0..<2 { try a.write("new\(i)", random(1_500_000)); _ = try Backup.run(sleeper(a)) }  // all in one data file
        a.isAway = false
        let stops = try sleeper(a)
        stops.failBeforeForgettingCopied = true
        XCTAssertThrowsError(try Backup.run(stops))
        let asleep = try sleeper(b)
        try asleep.beginWriting { _ in }
        try append(1_000_000, asleep)
        _ = try Backup.run(sleeper(a, expires: 0))
        // It looked at the lock just before it fell asleep.
        asleep.ignoresLostLock = true
        try append(1_000_000, asleep)
        asleep.ignoresLostLock = false
        asleep.endWriting()
        XCTAssertEqual(try a.open().verify().problems, [])
        try a.assertRestores()
        for m in [b, a, b] { try m.backup(); XCTAssertEqual(try m.open().verify().problems, []) }
    }
}
