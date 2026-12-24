import XCTest
@testable import TurnBackTimeCore

/// A computer falls asleep while it has the lock, another one takes over, and then the first
/// wakes up in the middle of what it was doing. Whatever the other one finished has to survive.
final class TakeoverTests: XCTestCase {
    typealias Machine = SharingTests.Machine

    /// What the computer that falls asleep (a) is doing.
    private enum Work {
        case backup, copying, merging, cleanup
        /// The first backup of a computer that was just added.
        case first
    }

    /// What the other one (b) does meanwhile.
    private enum Meanwhile: CaseIterable {
        case backup, cleanup
        /// Is still at it when the first one wakes up, and only then finishes.
        case half
        /// Doesn't know that it took over from somebody, so it goes on where the first one was
        /// writing: after `unlock`, or after a takeover that had nothing to save.
        case unlock, nothing
        var isUnaware: Bool { self == .unlock || self == .nothing }
    }

    /// The moments when the first computer can fall asleep: whenever it tells or asks something,
    /// and right after it looked at the lock. This does something at one of them.
    private final class Moments {
        var count = 0, at: Int, then: () throws -> Void = {}
        init(at: Int) { self.at = at }
        func pass() {
            count += 1
            guard count == at else { return }
            do { try then() } catch { XCTFail("the other computer: \(error)") }
        }
    }

    private func open(_ m: Machine, expires: TimeInterval = 900, maxFileSize: Int64 = 2 << 20) throws -> Repository {
        let r = try m.open()
        (r.lockExpires, r.lockBeat, r.maxFileSize) = (expires, 1000, maxFileSize)
        return r
    }

    /// False when there is no such moment any more.
    private func sleeps(during work: Work, at moment: Int, _ meanwhile: Meanwhile) throws -> Bool {
        let label = "\(work), asleep at \(moment), \(meanwhile)"
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        defer { withExtendedLifetime(s) {} }
        // Either it needs new data files all the time, or both write in the same one, and so much
        // that it isn't all written at once.
        let limit: Int64 = meanwhile.isUnaware ? 1 << 30 : 2 << 20
        let size = meanwhile.isUnaware ? 20 << 20 : 1_500_000
        try a.write("f", "a"); try b.write("f", "b")
        try a.write("old", random(1_500_000))
        if work == .first { try b.create(); try b.backup(); try a.join() } else { try a.create(); try a.backup(); try b.join(); try b.backup() }
        for m in [a, b] { var c = try m.home.load("Test"); c.keepVersions = 1; try m.home.save(c) }
        try b.write("g", random(100_000)); try b.backup()
        var kept: Set<Data> = []
        if work == .copying || work == .merging {
            try a.backup()
            a.isAway = true
            for i in 0..<2 {  // two commits, and with small data files each goes on in a new one
                let new = random(i == 0 ? size : 1_500_000)
                try a.write("new\(i)", new); kept.insert(sha256(new))
                XCTAssertTrue(try Backup.run(open(a, maxFileSize: limit)).offline)
            }
            // From here on, those versions are only in what is waiting.
            for i in 0..<2 { try a.write("new\(i)", random(100_000)) }
            a.isAway = false
            if work == .merging { try b.write("g", random(100_000)); try b.backup() }
        } else {
            for i in 0..<3 { try a.write("new\(i)", random(i == 0 ? size : 1_500_000)) }
            if work == .cleanup { try a.backup(); try a.write("old", random(1_500_000)); try a.backup(); try b.backup() }
        }

        let precious = random(size / 2), moments = Moments(at: moment), asleep = try open(a, maxFileSize: limit)
        var half: Repository?, finished = Date.distantPast
        moments.then = {
            try b.write("precious", precious)
            switch meanwhile {
            case .backup: _ = try Backup.run(self.open(b, expires: 0))
            case .cleanup:
                _ = try Backup.run(self.open(b, expires: 0))
                _ = try b.open().cleanup(minimumWaste: 0, now: Date() + 40 * 86400)
            case .half:
                let r = try self.open(b, expires: 0)
                try r.beginWriting { _ in }
                for i in 0..<3 {
                    let data = random(1_500_000) + Data([UInt8(i)])
                    let (h, p) = try r.cipher.pack(.object, data, hash: r.cipher.hash(data))
                    _ = try r.writer!.append(h, p)
                }
                try r.writer!.flush()
                half = r
            case .unlock:
                XCTAssertThrowsError(try b.backup()) { XCTAssertTrue($0 is Repository.Busy, "\($0)") }
                try b.open().forceUnlock()
                _ = try Backup.run(self.open(b, maxFileSize: limit))
            case .nothing:
                XCTAssertEqual(try self.open(b, expires: 0).cleanup(minimumWaste: .max).rewrittenFiles, 0)
                _ = try Backup.run(self.open(b, maxFileSize: limit))
            }
            if half == nil { XCTAssertEqual(try b.open().verify().problems, [], "\(label), before it wakes up") }
            finished = Date()
        }
        // Between looking and writing there is no way to know, so then only a new data file helps.
        asleep.lookedAtLock = { if !meanwhile.isUnaware { moments.pass() } }
        let asks = { moments.pass(); return false }
        do {
            if work == .cleanup {
                _ = try asleep.cleanup(minimumWaste: 0, now: Date() + 40 * 86400, log: { _ in moments.pass() }, cancelled: asks)
            } else {
                _ = try Backup.run(asleep, log: { _ in moments.pass() }, cancelled: asks, progress: { _ in moments.pass() })
            }
        } catch {
            // Or it finds a file where it wanted to begin one, when it slept just before that,
            // or doesn't find what it was reading, because that was cleaned up.
            let code = (error as? BackupError)?.code
            XCTAssertTrue(error is Repository.LostLock || code == EEXIST || (code == ENOENT && meanwhile == .cleanup), "\(label): \(error)")
        }
        asleep.endWriting()
        guard moments.count >= moment else { return false }
        XCTAssertGreaterThan(finished, .distantPast, label)

        if let half {
            XCTAssertNoThrow(try half.commit(run: nil), label)
            XCTAssertNoThrow(try half.finishWriting(), label)
            half.endWriting()
        }
        // First what is there without any help, and then whether both can go on.
        XCTAssertEqual(try b.open().verify().problems, [], label)
        if half == nil { try b.assertRestores(label) }
        for m in [b, a] { XCTAssertEqual(try m.backup().warnings, [], label) }
        XCTAssertEqual(try b.open().verify().problems, [], label)
        for m in [a, b] { try m.assertRestores(label) }
        XCTAssertTrue(try b.versions().values.contains { $0.contains(sha256(precious)) }, label)
        let all = try a.versions().values.reduce(into: Set<Data>()) { $0.formUnion($1) }
        XCTAssertTrue(kept.isSubset(of: all), "\(label): a version made without the drive is gone")
        return true
    }

    private func sweep(_ work: Work, _ all: [Meanwhile]) {
        // Every moment on its own, a few at a time: they mostly wait for the disk.
        let tasks = 6
        for meanwhile in all {
            var tried = 0, slept = 0, isDone = false
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: tasks) { _ in
                while true {
                    let moment: Int? = lock.withLock { if isDone { return nil }; tried += 1; return tried }
                    guard let moment else { return }
                    do {
                        let didSleep = try self.sleeps(during: work, at: moment, meanwhile)
                        lock.withLock { if didSleep { slept += 1 } else { isDone = true } }
                    } catch {
                        XCTFail("\(work), \(moment), \(meanwhile): \(error)")
                        lock.withLock { isDone = true }
                    }
                }
            }
            XCTAssertGreaterThanOrEqual(slept, 5, "\(work), \(meanwhile)")
        }
    }

    // The combinations that differ. All of them take a few minutes, mostly for flushing the disk.
    func testAsleepDuringABackup() { sweep(.backup, Meanwhile.allCases) }
    func testAsleepWhileCopying() { sweep(.copying, [.backup, .half, .unlock]) }
    func testAsleepWhileMerging() { sweep(.merging, [.backup, .half]) }
    func testAsleepDuringACleanup() { sweep(.cleanup, [.backup, .cleanup, .half]) }
    func testAsleepDuringTheFirstBackup() { sweep(.first, [.backup, .half]) }

    /// What is left of a large backup or cleanup can be many data files. It looks before each one.
    func testLosesTheLockWhileDeletingLeftovers() throws {
        for isWaiting in [false, true] {
            let s = try Sandbox(), a = try Machine("a", s), lock = s.destination + "/lock"
            defer { withExtendedLifetime(s) {} }
            try a.write("f", "a")
            try a.create(); try a.backup()
            if isWaiting { a.isAway = true; try a.write("g", "new"); try a.backup(); a.isAway = false }
            let leftovers = (2...7).map { s.destination + "/" + DataFile.name($0) }
            for path in leftovers { try Data("left".utf8).write(to: URL(fileURLWithPath: path)) }
            let r = try open(a)
            var looks = 0
            // The first is when it gets the lock.
            r.lookedAtLock = { looks += 1; if looks == 3 { unlink(lock) } }
            XCTAssertThrowsError(try Backup.run(r)) { XCTAssertTrue($0 is Repository.LostLock, "\($0)") }
            XCTAssertEqual(leftovers.filter(Disk.exists).count, 4, "waiting \(isWaiting)")
        }
    }

    /// A computer that is asleep can have its lock open, and then a network drive doesn't delete it.
    func testTheOldLockIsStillOpen() throws {
        defer { Disk.openElsewhereForTests = nil }
        for unlocks in [false, true] {
            let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s), lock = s.destination + "/lock"
            defer { withExtendedLifetime(s) {} }
            try a.write("f", "a"); try b.write("f", "b")
            try a.create(); try a.backup(); try b.join(); try b.backup()
            try a.write("new", random(3_000_000))
            let asleep = try open(a), before = Set(try s.dataFiles())
            try asleep.beginWriting { _ in }
            Disk.openElsewhereForTests = try Disk.status(lock).st_ino
            if unlocks { XCTAssertNoThrow(try b.open().forceUnlock()) }
            // The first one knows that it took over, and the next ones can go on as always.
            for i in 0..<3 {
                try b.write("g", "\(i)")
                XCTAssertNoThrow(try Backup.run(open(b, expires: i == 0 ? 0 : 900)), "unlocks \(unlocks), \(i)")
                XCTAssertFalse(Disk.exists(lock))
                if i == 0, !unlocks { XCTAssertNotEqual(Set(try s.dataFiles()), before) }
            }
            XCTAssertThrowsError(try asleep.confirmLock()) { XCTAssertTrue($0 is Repository.LostLock, "\($0)") }
            asleep.endWriting()
            let left = { try Disk.list(s.destination).filter { $0.hasPrefix("lock") } }
            XCTAssertEqual(try left().count, 1)
            Disk.openElsewhereForTests = nil
            // Now it can be deleted, by the next one that takes over.
            let again = try open(a)
            try again.beginWriting { _ in }
            _ = try Backup.run(open(b, expires: 0))
            again.endWriting()
            XCTAssertEqual(try left(), [])
            for m in [a, b] { try m.backup(); try m.assertRestores() }
            XCTAssertEqual(try b.open().verify().problems, [])
        }
    }

    /// Everything of the backup goes, except for the empty lock that can't be deleted yet.
    func testDeletesTheBackupWhileTheOldLockIsStillOpen() throws {
        defer { Disk.openElsewhereForTests = nil }
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        defer { withExtendedLifetime(s) {} }
        try a.write("f", "a"); try b.write("f", "b")
        try a.create(); try a.backup(); try b.join(); try b.backup()
        let asleep = try open(a)
        try asleep.beginWriting { _ in }
        Disk.openElsewhereForTests = try Disk.status(s.destination + "/lock").st_ino
        XCTAssertEqual(try open(b, expires: 0).deleteEverything(alsoOfOthers: true), [])
        XCTAssertEqual(try Disk.list(s.destination).filter { !$0.hasPrefix("lock.old-") }, [])
        XCTAssertFalse(Disk.exists(b.home.folder("Test")))
        asleep.endWriting()
    }

    /// A lock that can't be read just now doesn't mean that another computer has it.
    func testCannotReadTheLock() throws {
        let s = try Sandbox(), a = try Machine("a", s), lock = s.destination + "/lock"
        defer { withExtendedLifetime(s) {} }
        try a.write("f", "a")
        try a.create(); try a.backup()
        let r = try open(a)
        try r.beginWriting { _ in }
        chmod(lock, 0)
        XCTAssertThrowsError(try r.confirmLock()) { XCTAssertEqual(($0 as? BackupError)?.code, EACCES, "\($0)") }
        chmod(lock, 0o600)
        XCTAssertNoThrow(try r.confirmLock())
        r.endWriting()
        XCTAssertFalse(Disk.exists(lock))
    }

    /// The last computer deletes the backup, and meanwhile another one starts to use it.
    func testAsleepWhileDeletingTheBackup() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        defer { withExtendedLifetime(s) {} }
        try a.write("f", random(100_000)); try b.write("precious", random(100_000))
        try a.create(); try a.backup(); try b.join()
        let before = Set(try s.dataFiles()), asleep = try open(a)
        var looks = 0
        asleep.lookedAtLock = {
            looks += 1
            guard looks == 2 else { return }  // the first is before it knows that nobody else is there
            do { _ = try Backup.run(self.open(b, expires: 0)) } catch { XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try asleep.deleteEverything()) { XCTAssertTrue($0 is Repository.LostLock, "\($0)") }
        let new = Set(try s.dataFiles()).subtracting(before)
        XCTAssertFalse(new.isEmpty)
        XCTAssertTrue(Disk.exists(s.destination + "/repository.json"))
        XCTAssertNoThrow(try b.open().openShare())
    }
}
