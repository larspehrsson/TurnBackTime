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
        asleep.lookedAtLock = { moments.pass() }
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
            if s.isOnRealShare { throw XCTSkip("a real drive needs two connections for this") }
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
                if i == 0 { XCTAssertNotEqual(Set(try s.dataFiles()), before) }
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

    /// As long as nothing is saved, the first computer can still be in the middle of writing. So the lock stays
    /// behind for the next one, looking abandoned, also to a version that only knows the date.
    func testNothingSavedAfterTakingOver() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s), lock = s.destination + "/lock"
        defer { withExtendedLifetime(s) {} }
        try a.write("f", "a"); try b.write("f", "b")
        try a.create(); try a.backup(); try b.join(); try b.backup()
        try a.write("new", random(3_000_000))
        let asleep = try open(a), files = try s.dataFiles()
        try asleep.beginWriting { _ in }

        var tokens: Set<String> = []
        func assertGivenUp(_ message: String) throws {
            let left = try JSON.decoder().decode(Repository.Lock.self, from: Data(contentsOf: URL(fileURLWithPath: lock)))
            XCTAssertEqual(left.machine, "", message)
            XCTAssertNotNil(left.beat, message)
            XCTAssertTrue(tokens.insert(try XCTUnwrap(left.token)).inserted, message)
            XCTAssertLessThan(try Disk.status(lock).modified, Int64(Date().timeIntervalSince1970 - 86400) * 1_000_000_000, message)
            XCTAssertEqual(try Disk.list(s.destination).filter { $0.hasPrefix("lock") }, ["lock"], message)
            XCTAssertEqual(try s.dataFiles(), files, message)
        }
        try b.open().forceUnlock()
        try assertGivenUp("unlock")
        try b.open().forceUnlock()
        try assertGivenUp("unlock again")
        // From here on it isn't about the date.
        for i in 0..<3 {
            utimes(lock, nil)
            XCTAssertEqual(try open(b).cleanup(minimumWaste: .max).rewrittenFiles, 0)
            try assertGivenUp("cleanup \(i)")
            utimes(lock, nil)
            try b.write("big", random(20_000_000))
            let fails = try open(b)
            fails.failAfterBytes = Int64(i) * 5_000_000
            XCTAssertThrowsError(try Backup.run(fails)) { XCTAssertTrue("\($0)".contains("Simulated"), "\($0)") }
            try assertGivenUp("failed backup \(i)")
        }
        // Crashes just after it took over, and doesn't think that only its own lock was left.
        let crashes = try open(b)
        try crashes.lock()
        XCTAssertTrue(crashes.tookOver)
        let left = try Data(contentsOf: URL(fileURLWithPath: lock))
        crashes.unlock()
        try left.write(to: URL(fileURLWithPath: lock))
        let after = try open(b)
        try after.lock()
        XCTAssertTrue(after.tookOver)
        after.unlock()

        XCTAssertNoThrow(try Backup.run(open(b)))
        XCTAssertFalse(Disk.exists(lock))
        XCTAssertGreaterThan(try s.dataFiles().count, files.count)
        XCTAssertThrowsError(try asleep.confirmLock()) { XCTAssertTrue($0 is Repository.LostLock, "\($0)") }
        asleep.endWriting()
        // And then everything is as always.
        let next = try open(a)
        try next.lock()
        XCTAssertFalse(next.tookOver)
        next.unlock()
        XCTAssertFalse(Disk.exists(lock))
        for m in [a, b] { try m.backup(); try m.assertRestores(); XCTAssertEqual(try m.open().verify().problems, []) }
    }

    /// While one moves the old lock away, the other one can be quicker with a new one. That one has to know too.
    func testTwoFindAnOldLock() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        defer { withExtendedLifetime(s) {} }
        try a.write("f", "a"); try b.write("f", "b")
        try a.create(); try a.backup(); try b.join(); try b.backup()
        for i in 0..<150 {
            try JSON.encoder().encode(Repository.Lock(machine: "gone", host: "gone", since: Date(), token: "old", beat: 3))
                .write(to: URL(fileURLWithPath: s.destination + "/lock"))
            let both = [try open(a, expires: 0), try open(b, expires: 0)]
            for r in both { try r.openShare() }
            DispatchQueue.concurrentPerform(iterations: 2) { n in
                if i % 3 > 0 { usleep(UInt32.random(in: 0...(i % 3 == 1 ? 1000 : 20_000))) }
                if (try? both[n].lock()) != nil { XCTAssertTrue(both[n].tookOver, "\(i)") }
            }
            for r in both { r.endWriting() }
            for name in try Disk.list(s.destination) where name.hasPrefix("lock") { unlink(s.destination + "/" + name) }
        }
    }

    /// Everything of the backup goes, except for the empty lock that can't be deleted yet.
    func testDeletesTheBackupWhileTheOldLockIsStillOpen() throws {
        defer { Disk.openElsewhereForTests = nil }
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        defer { withExtendedLifetime(s) {} }
        if s.isOnRealShare { throw XCTSkip("a real drive needs two connections for this") }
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
        if s.isOnRealShare { throw XCTSkip("some servers don't let chmod be undone") }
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

    /// A lock that another computer left behind, last touched so many seconds ago.
    private func leave(_ lock: Data, in s: Sandbox, age: TimeInterval) throws {
        let path = s.destination + "/lock"
        try lock.write(to: URL(fileURLWithPath: path))
        let date = timeval(tv_sec: Int(Date().timeIntervalSince1970 - age), tv_usec: 0)
        XCTAssertEqual(utimes(path, [date, date]), 0)
    }

    private func abandoned(beat: Int? = 3) throws -> Data {
        try JSON.encoder().encode(Repository.Lock(machine: "gone", host: "gone", since: Date(), token: "old", beat: beat))
    }

    /// It falls asleep after it saw that the lock is its own, and before it writes in it that it is at work.
    func testBeatIntoANewLock() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s), lock = s.destination + "/lock"
        defer { withExtendedLifetime(s) {} }
        try a.write("f", "a"); try b.write("f", "b")
        try a.create(); try a.backup(); try b.join(); try b.backup()
        let asleep = try open(a), awake = try open(b, expires: 0)
        var looks = 0, new: Data?
        let woke = expectation(description: "went on")
        asleep.lookedAtLock = {
            looks += 1
            if looks == 3 { woke.fulfill() }  // once more, to be sure that the first beat is over
            guard looks == 2 else { return }  // the first is when it gets the lock
            do {
                try awake.openShare()
                try awake.lock()
                new = try Data(contentsOf: URL(fileURLWithPath: lock))
            } catch { XCTFail("\(error)") }
        }
        asleep.lockBeat = 0.05
        try asleep.openShare()
        try asleep.lock()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { asleep.lookedAtLock() }
        wait(for: [woke], timeout: 10)
        XCTAssertNotNil(new)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: lock)), new, "it wrote in the lock of the other one")
        XCTAssertNoThrow(try awake.confirmLock())
        XCTAssertThrowsError(try asleep.confirmLock()) { XCTAssertTrue($0 is Repository.LostLock, "\($0)") }
        asleep.unlock()
        awake.unlock()

        // And it does show that it is at work, in something that can be read every time.
        try a.backup()
        let r = try open(a)
        r.lockBeat = 0.01
        try r.openShare()
        try r.lock()
        Thread.sleep(forTimeInterval: 0.5)
        let left = try JSON.decoder().decode(Repository.Lock.self, from: Data(contentsOf: URL(fileURLWithPath: lock)))
        XCTAssertGreaterThan(try XCTUnwrap(left.beat), 5)
        r.unlock()
        XCTAssertFalse(Disk.exists(lock))
    }

    /// Last touched when the clock of the drive was wrong.
    func testLockFromTheFuture() throws {
        let s = try Sandbox(), a = try Machine("a", s)
        defer { withExtendedLifetime(s) {} }
        try a.write("f", "a")
        try a.create(); try a.backup()
        for minutes in [-14.0, 14] {
            try leave(abandoned(), in: s, age: minutes * 60)
            XCTAssertThrowsError(try a.backup()) { XCTAssertTrue($0 is Repository.Busy, "\($0)") }
        }
        for minutes in [-16.0, -100_000, 16] {
            try leave(abandoned(), in: s, age: minutes * 60)
            let r = try open(a)
            XCTAssertNoThrow(try r.openShare())
            XCTAssertNoThrow(try r.lock(), "\(minutes)")
            XCTAssertTrue(r.tookOver)
            r.unlock()
            try a.backup()
        }
        let r = try open(a), now = try XCTUnwrap(r.timeOnTheDrive())
        XCTAssertLessThan(abs(now.timeIntervalSinceNow), 60)
        XCTAssertEqual(try Disk.list(s.destination).filter { $0.hasPrefix("lock") }, [])
        a.isAway = true
        XCTAssertNil(r.timeOnTheDrive())
    }

    /// A Mac made from a copy of another one's disk has the same `machine-id`, but isn't that one after a crash.
    func testCopyOfAnotherMac() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s), lock = s.destination + "/lock"
        defer { withExtendedLifetime(s) {} }
        try a.write("f", "a")
        try a.create(); try a.backup()
        try FileManager.default.copyItem(atPath: a.home.path, toPath: b.home.path)
        let first = try open(a), copy = try open(b)
        copy.hardware = "another Mac"
        try first.openShare()
        try first.lock()
        try copy.openShare()
        XCTAssertThrowsError(try copy.lock()) { XCTAssertTrue($0 is Repository.Busy, "\($0)") }
        copy.endWriting()
        XCTAssertNoThrow(try first.confirmLock())
        let left = try Data(contentsOf: URL(fileURLWithPath: lock)), hardware = try XCTUnwrap(first.hardware)
        XCTAssertFalse(String(decoding: left, as: UTF8.self).contains(hardware), "that is nobody's business")
        first.unlock()

        // Left over from a crash: at once for the one that it is from, and after 15 minutes for the other one.
        try left.write(to: URL(fileURLWithPath: lock))
        XCTAssertThrowsError(try copy.lock()) { XCTAssertTrue($0 is Repository.Busy, "\($0)") }
        copy.endWriting()
        copy.lockExpires = 0
        XCTAssertNoThrow(try copy.lock())
        copy.unlock()
        try left.write(to: URL(fileURLWithPath: lock))
        XCTAssertNoThrow(try first.lock())
        XCTAssertFalse(first.tookOver)
        first.unlock()
        // An older version doesn't say what it runs on.
        var old = try JSON.decoder().decode(Repository.Lock.self, from: left)
        old.hardware = nil
        try JSON.encoder().encode(old).write(to: URL(fileURLWithPath: lock))
        XCTAssertNoThrow(try first.lock())
        first.unlock()
    }

    /// Stopped between making the lock and writing in it. Nobody can tell whose it is.
    func testUnreadableLock() throws {
        let s = try Sandbox(), a = try Machine("a", s)
        defer { withExtendedLifetime(s) {} }
        try a.write("f", "a")
        try a.create(); try a.backup()
        for content in [Data(), Data("{\"machine\":\"go".utf8), Data("nonsense".utf8), try abandoned() + Data("}".utf8)] {
            try leave(content, in: s, age: 14 * 60)
            XCTAssertThrowsError(try a.backup()) {
                XCTAssertTrue($0 is Repository.Busy, "\($0)")
                XCTAssertTrue("\($0)".contains("by itself after 15 minutes, or at once with: turnback unlock --backup \"Test\""), "\($0)")
            }
            try leave(content, in: s, age: 16 * 60)
            let r = try open(a)
            XCTAssertNoThrow(try r.lock())
            XCTAssertTrue(r.tookOver)
            r.unlock()
            XCTAssertNoThrow(try a.backup())
            XCTAssertFalse(Disk.exists(s.destination + "/lock"))
            try leave(content, in: s, age: 0)
            try a.open().forceUnlock()
            XCTAssertNoThrow(try a.backup())
        }
        // An old version that doesn't show whether it is at work can take hours.
        try leave(abandoned(beat: nil), in: s, age: 86400)
        XCTAssertThrowsError(try a.backup()) { XCTAssertTrue("\($0)".contains("If that isn't true, run: turnback unlock"), "\($0)") }
        try a.open().forceUnlock()
        XCTAssertNoThrow(try a.backup())
    }

    /// The drive is full, or goes away, just then.
    func testCannotWriteTheLock() throws {
        let s = try Sandbox(), a = try Machine("a", s)
        defer { withExtendedLifetime(s) {} }
        try a.write("f", "a")
        try a.create(); try a.backup()
        let r = try open(a)
        try r.openShare()
        // No file of this process can get any larger now.
        var before = rlimit()
        getrlimit(RLIMIT_FSIZE, &before)
        signal(SIGXFSZ, SIG_IGN)
        var none = before
        none.rlim_cur = 0
        setrlimit(RLIMIT_FSIZE, &none)
        let result = Result { try r.lock() }
        setrlimit(RLIMIT_FSIZE, &before)
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual(($0 as? BackupError)?.code, EFBIG, "\($0)") }
        r.endWriting()
        XCTAssertEqual(try Disk.list(s.destination).filter { $0.hasPrefix("lock") }, [])
        XCTAssertNoThrow(try a.backup())
    }

    /// The drive doesn't answer for a moment, just after a commit. Others can have seen that already.
    func testCannotReadTheLockAfterACommit() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s), lock = s.destination + "/lock"
        defer { withExtendedLifetime(s) {} }
        if s.isOnRealShare { throw XCTSkip("some servers don't let chmod be undone") }
        try a.write("f", "a"); try b.write("f", "b")
        try a.create(); try a.backup(); try b.join(); try b.backup()
        let before = try s.dataFiles()
        try leave(abandoned(), in: s, age: 3600)
        let r = try open(b), other = try open(a)
        try r.beginWriting { _ in }
        var looks = 0
        r.lookedAtLock = { looks += 1; if looks == 2 { chmod(lock, 0) } }  // right before it writes
        XCTAssertThrowsError(try r.commit(run: nil)) { XCTAssertEqual(($0 as? BackupError)?.code, EACCES, "\($0)") }
        chmod(lock, 0o600)
        try other.openShare()
        XCTAssertTrue(try other.followTheShare())
        r.endWriting()
        XCTAssertGreaterThan(try s.dataFiles().count, before.count)
        XCTAssertTrue(Disk.exists(lock), "it doesn't know whether it saved anything")
        for m in [a, b] { try m.backup(); try m.assertRestores(); XCTAssertEqual(try m.open().verify().problems, []) }
    }

    /// It has nothing saved, and another one took over. Not being able to open the lock is no reason to put that one's away.
    func testCannotOpenTheLockOfTheNextOne() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s), lock = s.destination + "/lock"
        defer { withExtendedLifetime(s) {} }
        if s.isOnRealShare { throw XCTSkip("some servers don't let chmod be undone") }
        try a.write("f", "a"); try b.write("f", "b")
        try a.create(); try a.backup(); try b.join(); try b.backup()
        try leave(abandoned(), in: s, age: 3600)
        let asleep = try open(a), next = try open(b, expires: 0)
        try asleep.beginWriting { _ in }
        XCTAssertTrue(asleep.tookOver)
        try next.beginWriting { _ in }
        chmod(lock, 0o400)
        asleep.endWriting()
        XCTAssertNoThrow(try next.confirmLock())
        chmod(lock, 0o600)
        next.endWriting()
        // Its own does go away, for the next one to find.
        try asleep.beginWriting { _ in }
        chmod(lock, 0o400)
        asleep.endWriting()
        XCTAssertFalse(Disk.exists(lock))
        try next.lock()
        XCTAssertTrue(next.tookOver)
        next.unlock()
    }

    /// It says why it can't take over, instead of only that it can't.
    func testCannotTakeOver() throws {
        let s = try Sandbox(), a = try Machine("a", s), lock = s.destination + "/lock"
        defer { withExtendedLifetime(s) {} }
        if s.isOnRealShare { throw XCTSkip("some servers don't let chmod be undone") }
        try a.write("f", "a")
        try a.create(); try a.backup()
        try leave(abandoned(), in: s, age: 0)
        try a.open().forceUnlock()
        for (path, not, normal) in [(s.destination, mode_t(0o500), mode_t(0o700)), (lock, 0, 0o600)] {
            chmod(path, not)
            XCTAssertThrowsError(try a.backup()) { XCTAssertEqual(($0 as? BackupError)?.code, EACCES, "\($0)") }
            chmod(path, normal)
        }
        XCTAssertFalse(try a.backup().offline)
        XCTAssertFalse(Disk.exists(lock))
    }

    /// The other computer is done just then, so there is nothing to unlock any more.
    func testUnlockWhenItJustEnded() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        defer { withExtendedLifetime(s) {} }
        try a.write("f", "a")
        try a.create(); try a.backup(); try b.join()
        let r = try open(a), other = try open(b)
        try r.openShare()
        for i in 0..<400 {
            try r.lock()
            DispatchQueue.concurrentPerform(iterations: 2) { n in
                if n == 0 { usleep(UInt32.random(in: 0...100)); return r.unlock() }
                do { try other.forceUnlock() } catch { XCTFail("\(i): \(error)") }
            }
        }
        try a.backup()
        XCTAssertFalse(Disk.exists(s.destination + "/lock"))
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
