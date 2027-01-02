import XCTest
@testable import TurnBackTimeCore

/// Several computers in one backup.
final class SharingTests: XCTestCase {
    /// A computer with its own files and settings, and its own way to the drive.
    final class Machine {
        let name: String
        let root: String
        let share: String
        var home: Home { Home(path: root + "/" + name) }
        var source: String { root + "/files-" + name }
        var mount: String { root + "/mount-" + name }
        var destination: String { mount + "/Test.turnbacktime" }
        var isAway = false { didSet { if isAway { unlink(mount) } else { symlink(share, mount) } } }

        init(_ name: String, _ s: Sandbox) throws {
            (self.name, root, share) = (name, s.root, s.share)
            try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
            symlink(share, mount)
        }

        func create() throws {
            _ = try Repository.create(BackupConfig(name: "Test", destination: destination, sources: [source]), password: "pw", home: home, iterations: 1000)
        }
        func join(_ role: Role? = nil) throws {
            _ = try Repository.connect(to: destination, password: "pw", as: role ?? .new(sources: [source]), home: home)
        }
        func open() throws -> Repository {
            let r = try Repository(named: "Test", home: home)
            r.maxFileSize = 2 << 20
            return r
        }
        @discardableResult func backup() throws -> BackupReport { try Backup.run(open()) }
        func write(_ name: String, _ data: Data) throws {
            let path = source + "/" + name
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: path))
        }
        func write(_ name: String, _ text: String) throws { try write(name, Data(text.utf8)) }
        func delete(_ name: String) throws { try FileManager.default.removeItem(atPath: source + "/" + name) }

        func assertRestores(_ message: String = "", from other: Machine? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
            let owner = other ?? self, to = root + "/restored-" + UUID().uuidString, repo = try open()
            if let other { repo.viewing = try XCTUnwrap(repo.computers().first { $0.name == other.name }).id }
            let r = try Restore.run(repo, path: owner.source, to: to)
            XCTAssertEqual(r.failures + r.notes, [], message, file: file, line: line)
            let a = try Sandbox.snapshot(owner.source), b = try Sandbox.snapshot(to + "/" + (owner.source as NSString).lastPathComponent)
            for key in Set(a.keys).union(b.keys) where a[key] != b[key] {
                XCTFail("\(message) \(name) from \(owner.name) \(key): \(a[key] ?? "missing") -> \(b[key] ?? "missing")", file: file, line: line)
            }
            try FileManager.default.removeItem(atPath: to)
        }

        /// All contents that each file of this computer ever had.
        func versions() throws -> [String: Set<Data>] {
            let repo = try open()
            try repo.openShare()
            var result: [String: Set<Data>] = [:]
            let id = try XCTUnwrap(repo.currentPlace()).id
            for v in try repo.catalog.versions(where: "kind=1 AND created_run IN (SELECT id FROM runs WHERE computer=\(id))", []) {
                let data = try v.chunks.reduce(Data()) { try $0 + repo.reader.contents(of: repo.catalog.object($1)) }
                result[try repo.path(of: v.node), default: []].insert(sha256(data))
            }
            return result
        }
    }

    private func size(_ s: Sandbox) throws -> Int64 {
        try s.dataFiles().reduce(0) { try $0 + Disk.status(s.destination + "/" + $1).st_size }
    }

    /// What each computer uses by itself and what they share is together everything that is stored.
    func testUsage() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s), c = try Machine("c", s)
        let common = random(400_000), old = random(200_000), later = random(50_000)
        try a.write("common", common)
        try a.write("mine", old)
        try a.create()
        try a.backup()
        let alone = try a.open().usage()
        XCTAssertEqual([alone.mine.files, alone.mine.versions, alone.shared, Int64(alone.others.count)], [2, 2, 0, 0])
        XCTAssertEqual(alone.mine.stored, try a.open().summary().stored)

        try a.write("mine", random(100_000))
        try a.write("gone", later)
        try a.backup()
        try a.delete("gone")
        try a.backup()
        try b.write("other name", common)
        try b.write("theirs", random(300_000))
        try b.join()
        try b.backup()
        // In common with what only an old version of the first one has, and with a deleted file.
        try c.write("old", old)
        try c.write("later", later)
        try c.join()
        try c.backup()
        try a.backup()

        let usage = try a.open().usage(), summary = try a.open().summary()
        XCTAssertEqual([usage.mine.files, usage.mine.bytes, usage.mine.versions], [summary.files, summary.bytes, summary.versions])
        XCTAssertEqual([usage.mine.files, usage.mine.versions], [2, 4])
        let others = try a.open().others(), ids = ["b", "c"].compactMap { name in others.first { $0.name == name }?.id }
        XCTAssertEqual(Set(usage.others.keys), Set(ids))
        XCTAssertEqual(ids.map { usage.others[$0]?.files }, [2, 2])
        XCTAssertEqual(ids.map { usage.others[$0]?.bytes }, [700_000, 250_000])
        func assertClose(_ stored: Int64?, _ bytes: Int64, line: UInt = #line) { XCTAssertEqual(Double(stored ?? -1), Double(bytes), accuracy: 5000, line: line) }
        assertClose(usage.mine.stored, 100_000)
        assertClose(usage.others[ids[0]]?.stored, 300_000)
        assertClose(usage.others[ids[1]]?.stored, 0)
        assertClose(usage.shared, 650_000)
        XCTAssertEqual(usage.total.stored + usage.shared, summary.stored)
        XCTAssertEqual(usage.total.files, 6)

        // The others see the same from their side.
        let theirs = try c.open().usage()
        XCTAssertEqual([theirs.shared, theirs.mine.stored, theirs.others[1]?.stored], [usage.shared, usage.others[ids[1]]?.stored, usage.mine.stored])
    }

    /// The log is about what happened on this Mac, and says whose files they were.
    func testRestoreOfAnotherComputerInTheLog() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        try a.write("f", "from a")
        try a.create()
        try a.backup()
        try b.write("g", "from b")
        try b.join()
        try b.backup()
        for name in ["a", "b"] {
            let repo = try b.open()
            repo.viewing = try XCTUnwrap(repo.computers().first { $0.name == name }).id
            _ = try Restore.run(repo, [.init(path: name == "a" ? a.source : b.source, selection: .latest)], to: s.root + "/there")
        }
        XCTAssertEqual(b.home.restores("Test").map(\.restored?.computer), ["a", nil])
        XCTAssertEqual(a.home.restores("Test").count, 0)
    }

    /// A computer that did nothing since another one cleaned up still finds everything.
    func testReadingAfterACleanupElsewhere() throws {
        for rounds in [1, 5] {  // with its own last commit still there, and gone
            let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
            try b.write("mine", random(300_000))
            try b.create()
            try b.backup()
            try a.join()
            for _ in 0..<5 { try a.write("busy", random(1_500_000)); try a.backup() }
            try b.write("mine", random(300_000))
            try b.backup()
            for _ in 0..<rounds { try a.write("busy", random(1_500_000)); try a.backup() }
            var config = try a.home.load("Test")
            config.keepVersions = 1
            try a.home.save(config)
            let before = Set(try s.dataFiles())
            XCTAssertGreaterThan(try a.open().cleanup(minimumWaste: 0, now: Date() + 31 * 86400).rewrittenFiles, 0)
            XCTAssertFalse(before.isSubset(of: try s.dataFiles()))
            let end = try b.open().catalog.head()
            if rounds == 5 { XCTAssertFalse(try s.dataFiles().contains(DataFile.name(end.end.file))) }

            let copy = b.root + "/copy-of-b"
            try FileManager.default.copyItem(atPath: b.home.path, toPath: copy)
            XCTAssertEqual(try Repository(named: "Test", home: Home(path: copy)).verify().problems, [], "no false alarm")
            try b.assertRestores("rounds \(rounds)")
            XCTAssertNotEqual(try b.open().catalog.head(), end)
            XCTAssertEqual(try b.versions().values.map(\.count), [2], "its own rules")
            try b.assertRestores(from: a)
            try b.write("mine", "new")
            try b.backup()
            try a.backup()
            for m in [a, b] { try m.assertRestores(); XCTAssertEqual(try m.open().verify().problems, []) }
        }
    }

    /// macOS remembers for some seconds how large a file on a network drive is. A backup of another computer that ended
    /// just now must not look like nothing new, because then it would be overwritten.
    func testOldSizeOfADataFile() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        defer { Disk.rememberedForTests = [:] }
        try a.write("x", "1")
        try a.create()
        try a.backup()
        try b.join()
        try b.write("y", "1")
        try b.backup()
        try a.backup()
        for round in 2..<5 {
            for name in try s.dataFiles() { Disk.rememberedForTests[a.destination + "/" + name] = try Disk.status(a.destination + "/" + name) }
            try b.write("y", "\(round)")
            try b.backup()
            try a.write("x", "\(round)")
            try a.backup()
            Disk.rememberedForTests = [:]
            try a.assertRestores(from: b)
            for m in [b, a] { try m.backup(); try m.assertRestores(); XCTAssertEqual(try m.versions().values.map(\.count), [round]) }
        }
    }

    /// What a cleanup deletes can still be open on another computer, that sleeps or restores. That is no problem, and
    /// nothing of it stays for good. The same for what a computer that crashed left.
    func testCleanupWhileADataFileIsOpen() throws {
        let s = try Sandbox(), a = try Machine("a", s)
        defer { Disk.openElsewhereForTests = nil }
        try a.write("x", random(300_000))
        try a.create()
        var config = try a.home.load("Test")
        config.keepVersions = 1
        try a.home.save(config)
        func cleanup() throws -> CleanupReport { try a.open().cleanup(minimumWaste: 0, now: Date() + 31 * 86400) }
        try a.backup()
        try a.write("x", random(300_000))
        try a.backup()
        let first = a.destination + "/" + DataFile.name(1)
        Disk.openElsewhereForTests = try Disk.status(first).st_ino
        XCTAssertEqual(try cleanup().problems, [])
        XCTAssertFalse(Disk.exists(first))
        XCTAssertEqual(try Disk.status(first + ".tmp").st_size, 0)
        Disk.openElsewhereForTests = nil
        try Data([10]).write(to: URL(fileURLWithPath: a.destination + "/lock.probe-" + UUID().uuidString))
        try a.write("x", random(300_000))
        try a.backup()
        XCTAssertEqual(try cleanup().problems, [])
        XCTAssertEqual(try Disk.list(a.destination).filter { $0.hasSuffix(".tmp") || $0.hasPrefix("lock") }, [])
        try a.assertRestores()
    }

    /// While a backup of this Mac is at work, that has the catalog.
    func testReadingDuringABackup() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        try b.write("mine", random(300_000))
        try b.create()
        try b.backup()
        try a.join()
        try a.write("x", "1")
        try a.backup()
        let writing = try b.open(), before = try writing.catalog.head()
        try b.assertRestores()
        XCTAssertEqual(try b.open().catalog.head(), before, "nothing is missing, so there was no need to look")
        let reading = try b.open()
        try reading.openShare()
        try writing.lock()
        XCTAssertFalse(try reading.followTheShare())
        writing.unlock()
        XCTAssertTrue(try reading.followTheShare())
        XCTAssertFalse(try reading.followTheShare(), "only once")
        XCTAssertNotEqual(try b.open().catalog.head(), before)
    }

    /// Both change the file that says what the backup is, when it is from before computers could share one.
    func testPasswordWhileAComputerIsAdded() throws {
        for isOlder in [false, true] {
            let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s), path = s.destination + "/repository.json"
            defer { withExtendedLifetime(s) {} }
            func info() throws -> RepositoryInfo { try JSON.decoder().decode(RepositoryInfo.self, from: Data(contentsOf: URL(fileURLWithPath: path))) }
            try a.write("f", "a"); try b.write("f", "b")
            try a.create(); try a.backup(); try b.join()
            var old = try info()
            old.format = 1
            try JSON.encoder().encode(old).write(to: URL(fileURLWithPath: path))
            if isOlder {
                // A version up to 0.1.41 changes it without the lock, while b is catching up.
                let joining = try b.open()
                joining.lookedAtLock = {
                    joining.lookedAtLock = {}
                    do { try a.open().changePassword(to: "new", iterations: 1000); XCTFail("b has the lock") } catch { XCTAssertTrue(error is Repository.Busy, "\(error)") }
                    do {
                        old.lockedKey = try LockedKey.lock(XCTUnwrap(a.home.keys.key(for: old.id)), password: "new", repository: old.id, iterations: 1000)
                        try JSON.encoder().encode(old).write(to: URL(fileURLWithPath: path))
                    } catch { XCTFail("\(error)") }
                }
                _ = try Backup.run(joining)
            } else {
                // b is added while the key is calculated from the password.
                let isDone = expectation(description: "changed"), changing = try a.open()
                DispatchQueue.global().async {
                    do { try changing.changePassword(to: "new", iterations: 10_000_000) } catch { XCTFail("\(error)") }
                    isDone.fulfill()
                }
                Thread.sleep(forTimeInterval: 0.2)
                try b.backup()
                XCTAssertNoThrow(try XCTUnwrap(info().lockedKey).unlock(password: "pw", repository: old.id), "that was too quick to test anything")
                wait(for: [isDone], timeout: 60)
            }
            XCTAssertEqual(try info().format, 2)
            XCTAssertNoThrow(try XCTUnwrap(info().lockedKey).unlock(password: "new", repository: old.id))
            XCTAssertFalse(Disk.exists(s.destination + "/lock"))
            for m in [a, b] { try m.backup(); try m.assertRestores() }
        }
    }

    /// b has twenty files in one data file that is mostly unused, so that a cleanup by a moves all of them.
    private func almostWasted(keepVersions: Int = 10) throws -> (s: Sandbox, a: Machine, b: Machine) {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        try b.create()
        for i in 10..<30 { try b.write("d\(i)/keep", random(30_000)); try b.write("d\(i)/busy", random(100_000)) }
        try b.backup()
        for i in 10..<30 { try b.write("d\(i)/busy", random(100)) }
        var config = try b.home.load("Test")
        (config.keepVersions, config.keepDays) = (keepVersions, 0)
        try b.home.save(config)
        try b.backup()
        try a.join()
        try a.write("f", "a")
        try a.backup()
        return (s, a, b)
    }

    /// As a cleanup does when everything is still needed: all of it is in new data files after this.
    private func moveEverything(_ s: Sandbox, by m: Machine) throws {
        let repo = try m.open(), files = try s.dataFiles()
        try repo.beginWriting { _ in }
        try repo.writer!.startNewFile()
        for o in try repo.catalog.db.query("SELECT id,hash,file,offset,stored,raw FROM objects ORDER BY file,offset", [], Catalog.object) {
            let r = try repo.reader.record(at: o.location, expecting: .object)
            try repo.catalog.moveObject(o, to: repo.writer!.append(r.header, r.payload), stored: o.stored)
        }
        try repo.commit(run: nil, full: true)
        for f in files { try Disk.discard(s.destination + "/" + f) }
        repo.finishWriting()
    }

    /// Another computer cleans up while this one restores, and a backup runs here too.
    func testRestoringDuringACleanupElsewhere() throws {
        for (keepVersions, backsUp) in [(1, false), (10, true), (1, true)] {
            let (s, a, b) = try almostWasted(keepVersions: keepVersions), label = "\(keepVersions) versions, backs up \(backsUp)"
            let before = try Sandbox.snapshot(b.source), files = try s.dataFiles(), to = b.root + "/there"
            var done = false
            let r = try Restore.run(b.open(), path: b.source, to: to) { r in
                guard r.restored == 11, !done else { return }
                done = true
                do {
                    if backsUp {
                        for i in 10..<30 { try b.write("d\(i)/keep", random(30_000)); try b.write("d\(i)/new", "new") }
                        try b.backup()
                    }
                    let c = try a.open().cleanup(minimumWaste: 0, now: Date() + 86400)
                    XCTAssertEqual(c.expiredVersions, keepVersions == 1 ? backsUp ? 40 : 20 : 0, label)
                    if keepVersions == 10 { try self.moveEverything(s, by: a) }
                } catch { XCTFail("\(label): \(error)") }
            }
            XCTAssertFalse(Set(files).isSubset(of: try s.dataFiles()), label)
            let after = try Sandbox.snapshot(to + "/files-b")
            // What is there is as it was at the start, and what isn't was reported.
            for (path, state) in after where state.contains("hash") { XCTAssertEqual(state, before[path], "\(label) \(path)") }
            if keepVersions == 1 && backsUp {
                XCTAssertGreaterThan(r.failures.count, 0, label)
                XCTAssertEqual(r.restored + r.failures.count, 40, label)
                XCTAssertTrue(r.failures.allSatisfy { $0.contains("/keep: This version isn't in the backup any more") }, "\(label): \(r.failures)")
            } else {
                XCTAssertEqual(r.failures + r.notes, [], label)
                XCTAssertEqual(Set(after.keys), Set(before.keys), label)
            }
            try b.assertRestores(label)
        }
    }

    func testVerifyDuringACleanupElsewhere() throws {
        for damages in [false, true] {
            let (s, a, b) = try almostWasted(keepVersions: 1)
            if damages {
                let repo = try b.open(), v = try repo.catalog.versions(where: "node=?", [.int(repo.find(b.source + "/d25/keep").node)])[0]
                let o = try repo.catalog.object(v.chunks[0])
                try s.damage(s.destination + "/" + DataFile.name(o.location.file), at: o.location.offset + 1000)
                try b.write("d26/keep", random(30_000))  // so that the file is rewritten nevertheless
            }
            let files = try s.dataFiles()
            var done = false
            let r = try b.open().verify(progress: { r in
                guard r.checked == 11, !done else { return }
                done = true
                do {
                    let c = try a.open().cleanup(minimumWaste: 0, now: Date() + 86400)
                    XCTAssertEqual(c.expiredVersions, 20)
                } catch { XCTFail("\(error)") }
            })
            if !damages { XCTAssertTrue(Set(files).isDisjoint(with: try s.dataFiles())) }
            XCTAssertEqual(r.problems.count, damages ? 1 : 0, "\(r.problems)")
            XCTAssertEqual(r.affected.count, damages ? 1 : 0, "\(r.affected)")
        }
    }

    /// While somebody else on this Mac loads the catalog, such as a backup that starts, and that is
    /// already old again. Nothing is damaged, so wait for it.
    func testReadingWhileTheCatalogIsLoaded() throws {
        for verifies in [false, true] {
            let (s, a, b) = try almostWasted()
            var done = false
            func move() {
                guard !done else { return }
                done = true
                do {
                    let other = try b.open(), lock = try File(b.home.folder("Test") + "/lock", O_RDWR | O_CREAT)
                    try moveEverything(s, by: a)
                    try other.openShare()
                    XCTAssertTrue(try other.followTheShare())
                    XCTAssertEqual(flock(lock.fd, LOCK_EX | LOCK_NB), 0)
                    try moveEverything(s, by: a)
                    DispatchQueue.global().asyncAfter(deadline: .now() + 1) { flock(lock.fd, LOCK_UN) }
                } catch { XCTFail("\(error)") }
            }
            if verifies {
                XCTAssertEqual(try b.open().verify(progress: { if $0.checked == 11 { move() } }).problems, [])
                done = false
                move()  // and right at the start
                XCTAssertEqual(try b.open().verify().problems, [])
            } else {
                let r = try Restore.run(b.open(), path: b.source, to: b.root + "/there") { if $0.restored == 11 { move() } }
                XCTAssertEqual(r.failures + r.notes, [])
                XCTAssertEqual(r.restored, 40)
            }
            XCTAssertTrue(done)
        }
    }

    /// Looking for the new place can fail too, when yet another cleanup comes in between.
    func testLooksOnceMore() throws {
        let (s, a, b) = try almostWasted(), repo = try b.open(), before = try repo.catalog.head()
        try repo.openShare()
        let reader = try FollowingReader(repo)
        try moveEverything(s, by: a)
        let newest = s.destination + "/" + (try XCTUnwrap(s.dataFiles().last))
        chmod(newest, 0)
        var tries = 0
        try reader.reading { _ in
            tries += 1
            if tries == 2 {
                chmod(newest, 0o600)
                try a.write("more", "more")
                try moveEverything(s, by: a)
            }
            if tries < 3 { throw BackupError("not there", code: ENOENT) }
        }
        XCTAssertNotEqual(try repo.catalog.head(), before)
        XCTAssertThrowsError(try reader.reading { _ in tries += 1; throw BackupError("damaged") })
        XCTAssertEqual(tries, 4, "nothing new, so not again")
    }

    /// A cleanup on another computer deletes data files one by one, while this Mac looks which there are.
    func testDataFilesThatDisappear() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        _ = try s.create()
        try s.backup()
        let repo = try s.open(), files = try repo.dataFiles(), stop = DispatchSemaphore(value: 0), done = expectation(description: "done")
        DispatchQueue.global().async {
            var number = 1
            while stop.wait(timeout: .now()) == .timedOut {
                number += 1
                let path = s.destination + "/" + DataFile.name(number)
                FileManager.default.createFile(atPath: path, contents: Data([1]))
                unlink(path)
            }
            done.fulfill()
        }
        for _ in 0..<3000 { XCTAssertEqual(try repo.dataFiles()[1], files[1]) }
        stop.signal()
        wait(for: [done], timeout: 10)
    }

    /// The drive is back, but no backup ran yet, and another computer cleaned up in the meantime.
    func testReadingBeforeTheNextBackup() throws {
        let (s, a, b) = try almostWasted(keepVersions: 1)
        b.isAway = true
        try b.write("d10/keep", "without the drive")
        try b.backup()
        try a.write("f", "only a backup")
        try a.backup()
        b.isAway = false
        XCTAssertEqual(try b.open().verify().problems, [], "nothing was moved")
        try b.assertRestores()
        XCTAssertGreaterThan(try a.open().cleanup(minimumWaste: 0, now: Date() + 86400).rewrittenFiles, 0)
        func restore(_ path: String) throws -> RestoreReport { try Restore.run(b.open(), path: b.source + path, to: s.root + "/to" + UUID().uuidString) }
        XCTAssertEqual(try restore("/d10/keep").restored, 1)
        let r = try restore("")
        XCTAssertEqual(r.restored, 1, "what waits here")
        XCTAssertEqual(r.failures.count, 39)
        XCTAssertTrue(r.failures.allSatisfy { $0.contains("Make a backup first") }, "\(r.failures)")
        for repairs in [false, true] {
            XCTAssertThrowsError(try b.open().verify(repairing: repairs)) { XCTAssertTrue("\($0)".contains("Make a backup first"), "\($0)") }
        }
        try b.backup()
        XCTAssertEqual(try b.open().verify().problems, [])
        try b.assertRestores()
    }

    /// The files of another computer as they are on the drive, and not as they were at this Mac's last backup.
    func testLookingForNew() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s), c = try Machine("c", s)
        try b.create()
        try a.join()
        try a.write("f", "one")
        try a.backup()
        func newest(_ repo: Repository) throws -> String {
            repo.viewing = try XCTUnwrap(repo.computers().first { $0.name == "a" }).id
            let to = s.root + "/to-" + UUID().uuidString
            XCTAssertEqual(try Restore.run(repo, path: a.source + "/f", to: to).failures, [])
            return try String(contentsOfFile: to + "/f", encoding: .utf8)
        }
        XCTAssertEqual(try b.open().computers().count, 0, "it never looked")
        XCTAssertTrue(try b.open().lookForNew(), "also before its own first backup")
        XCTAssertEqual(try newest(b.open()), "one")
        try b.write("g", "b")
        try b.backup()

        try a.write("f", "two"); try a.write("new", "new")
        try a.backup()
        try c.join()
        try c.backup()
        XCTAssertEqual(try newest(b.open()), "one")
        let repo = try b.open()
        XCTAssertTrue(try repo.lookForNew())
        XCTAssertFalse(try repo.lookForNew(), "only once")
        XCTAssertEqual(try newest(b.open()), "two")
        XCTAssertEqual(try repo.others().map(\.name), ["a", "c"])
        try b.assertRestores(from: a)
        XCTAssertFalse(Disk.exists(s.destination + "/lock"))

        // Not possible now. What is known stays.
        func assertFails(_ why: String, line: UInt = #line) throws {
            let repo = try b.open(), before = try repo.catalog.head()
            repo.busyWait = 0.01
            XCTAssertThrowsError(try repo.lookForNew(), line: line) { XCTAssertTrue("\($0)".contains(why), "\($0)", line: line) }
            XCTAssertEqual(try repo.catalog.head(), before, line: line)
            repo.viewing = try repo.others().first { $0.name == "a" }?.id
            XCTAssertEqual(try repo.versions(of: a.source + "/f").count, 2, line: line)
            XCTAssertEqual(try repo.completeRuns().count, 2, line: line)
        }
        b.isAway = true
        try a.write("f", "three")
        try a.backup()
        try assertFails("isn't connected")
        try b.write("g", "without the drive")
        try b.backup()
        try assertFails("wait on this Mac")
        b.isAway = false
        try assertFails("wait on this Mac")
        try b.backup()
        XCTAssertEqual(try newest(b.open()), "three")

        // Something else on this Mac is at it, and then not any more.
        try a.write("f", "four")
        try a.backup()
        let other = try b.open(), looking = try b.open()
        try other.openShare()
        try other.lock()
        looking.busyWait = 0.01
        XCTAssertThrowsError(try looking.lookForNew()) { XCTAssertTrue("\($0)".contains("another TurnBackTime process"), "\($0)") }
        looking.busyWait = 0.5
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.7) { other.unlock() }
        XCTAssertTrue(try looking.lookForNew())
        XCTAssertEqual(try newest(looking), "four")
    }

    func testFilesInCommonAreStoredOnce() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        let common = random(9 << 20)
        try a.write("holiday.mov", common)
        try a.write("notes", "of a")
        try a.create()
        try a.backup()
        let before = try size(s)

        try b.write("videos/copy.mov", common)
        try b.write("notes", "of b")
        try b.join()
        XCTAssertEqual(try b.open().currentPlace()?.id, nil, "only after its first backup")
        let report = try b.backup()
        XCTAssertEqual([report.newFiles, report.removedFiles], [2, 0])
        XCTAssertLessThan(try size(s) - before, 10_000, "the video isn't stored again")

        // Each one only sees and changes its own.
        XCTAssertEqual(try a.backup().removedFiles, 0)
        XCTAssertEqual(try a.open().computers().map(\.name), ["a", "b"])
        XCTAssertEqual(try a.open().others().map(\.name), ["b"])
        XCTAssertEqual(try a.open().summary().files, 2)
        XCTAssertEqual(try b.open().summary().files, 2)
        XCTAssertEqual(try a.open().completeRuns().count, 2)
        XCTAssertEqual(try b.open().completeRuns().count, 1)
        XCTAssertEqual(try a.open().search("notes", at: .everything).map(\.path), [a.source + "/notes"])
        XCTAssertThrowsError(try a.open().versions(of: b.source + "/notes"))
        for m in [a, b] {
            try m.assertRestores()
            XCTAssertEqual(try m.open().verify().problems, [])
        }

        // Files of the other one can be restored too.
        try a.assertRestores(from: b)
        try b.assertRestores(from: a)
        let looking = try a.open()
        looking.viewing = 2
        XCTAssertEqual(try looking.search("copy", at: .everything).map(\.path), [b.source + "/videos/copy.mov"])
        XCTAssertEqual(try looking.completeRuns().count, 1)

        // Programs from before this refuse it, instead of deleting the files of the others.
        let info = try JSON.decoder().decode(RepositoryInfo.self, from: Data(contentsOf: URL(fileURLWithPath: s.destination + "/repository.json")))
        XCTAssertEqual(info.format, 2)

        // One Mac is replaced by a new one.
        XCTAssertThrowsError(try Machine("c", s).join(.only)) { XCTAssertEqual(($0 as? ChooseComputer)?.computers.map(\.name), ["a", "b"]) }
        let c = try Machine("c", s)
        XCTAssertFalse(Disk.exists(c.home.configPath("Test")))
        try c.join(.continuing(2))
        XCTAssertEqual(try c.open().config.sources, [b.source])
        XCTAssertEqual(try c.open().summary().files, 2)
        XCTAssertEqual(try c.backup().unchangedFiles, 2)
        XCTAssertEqual(try a.backup().unchangedFiles, 2)
        XCTAssertEqual(try a.open().computers().map(\.name), ["a", "c"])
        XCTAssertThrowsError(try b.backup()) { XCTAssertTrue("\($0)".contains("took over"), "\($0)") }

        // The first one leaves. What the other still needs stays.
        XCTAssertThrowsError(try a.open().deleteEverything())
        try a.open().leave()
        XCTAssertFalse(Disk.exists(a.home.configPath("Test")))
        XCTAssertEqual(try c.backup().unchangedFiles, 2)
        XCTAssertEqual(try c.open().computers().map(\.name), ["c"])
        XCTAssertEqual(try c.open().verify().problems, [])
        let to = s.root + "/last"
        XCTAssertEqual(try Restore.run(c.open(), path: b.source, to: to).failures, [])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: to + "/files-b/videos/copy.mov")), common)
        XCTAssertEqual(try c.open().catalog.db.number("SELECT count(*) FROM nodes WHERE name IN ('files-a','holiday.mov')"), 0)
        XCTAssertEqual(try c.open().deleteEverything(), [])
        XCTAssertFalse(Disk.exists(s.destination))
    }

    /// The last one to leave takes the backup with it, also when it didn't know that it is the last.
    func testEveryoneLeaves() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        try a.write("f", "a"); try b.write("f", "b")
        try a.create()
        try a.backup()
        try b.join()
        try b.backup()
        XCTAssertThrowsError(try a.open().leave(), "a hasn't heard of b yet")
        XCTAssertThrowsError(try a.open().deleteEverything()) { XCTAssertTrue("\($0)".contains("files of b"), "\($0)") }
        try a.backup()
        try a.open().leave()
        XCTAssertEqual(try b.open().others().map(\.name), ["a"], "b hasn't heard that a left")
        XCTAssertEqual(try b.open().leave(), [])
        XCTAssertFalse(Disk.exists(s.destination))
        XCTAssertFalse(Disk.exists(b.home.configPath("Test")))
    }

    /// What waits here is deleted too, and doesn't keep the rest from being deleted.
    func testDeletingWithWaitingVersions() throws {
        for isShared in [false, true] {
            let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
            try a.write("f", "one"); try b.write("f", "b")
            try a.create()
            try a.backup()
            a.isAway = true
            try a.write("f", "two")
            try a.backup()
            a.isAway = false
            if isShared {
                try b.join()
                try b.backup()
                XCTAssertThrowsError(try a.open().deleteEverything()) { XCTAssertTrue("\($0)".contains("files of b, which this Mac didn't know yet") && "\($0)".contains("Make a backup with the drive connected first"), "\($0)") }
                XCTAssertEqual(try a.backup().unchangedFiles, 1, "nothing is lost")
                XCTAssertEqual(try a.versions().values.map(\.count), [2])
                try a.open().leave()
                try b.assertRestores()
            } else {
                XCTAssertEqual(try a.open().deleteEverything(), [])
                XCTAssertFalse(Disk.exists(s.destination))
            }
            XCTAssertFalse(Disk.exists(a.home.folder("Test")))
        }
    }

    /// The same path on two computers, such as /Users/lars/Documents.
    func testSamePathOnTwoComputers() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        try a.write("same", "of a")
        try a.create()
        try a.backup()
        try b.join(.new(sources: [a.source]))
        rename(a.source, s.root + "/aside")
        try a.write("same", "of b")
        try a.write("other", "only b")
        XCTAssertEqual(try b.backup().newFiles, 2)
        XCTAssertEqual(try b.open().versions(of: a.source + "/same").count, 1)
        try FileManager.default.removeItem(atPath: a.source)
        rename(s.root + "/aside", a.source)
        XCTAssertEqual(try a.backup().unchangedFiles, 1)
        try a.assertRestores()
    }

    /// Two people with the same user name: without a place in the backup, the files of the other one
    /// aren't taken for this Mac's own.
    func testNoPlaceInTheBackup() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s), c = try Machine("c", s)
        try a.write("letter", "of a")
        try a.create()
        try a.backup()
        func assertNothing(_ m: Machine, _ why: String, line: UInt = #line) throws {
            let repo = try m.open(), path = a.source + "/letter"
            for look in [{ _ = try repo.list("/") }, { _ = try repo.versions(of: path) }, { _ = try Restore.run(repo, path: path, overwrite: true) },
                         { _ = try repo.cleanup(dryRun: true, purging: path) }] {
                XCTAssertThrowsError(try look(), line: line) { XCTAssertTrue("\($0)".contains(why), "\($0)", line: line) }
            }
            XCTAssertEqual(try repo.noPlace()?.description.contains(why), true, line: line)
            XCTAssertEqual(try repo.children(of: nil, at: .everything).count, 0, line: line)
            XCTAssertEqual(try repo.search("letter", at: .everything).count, 0, line: line)
            XCTAssertEqual(try repo.summary().files, 0, line: line)
            XCTAssertNil(repo.present(at: path), line: line)
            XCTAssertNil(repo.entry(for: path), line: line)
            // Those of the others can be seen.
            repo.viewing = 1
            XCTAssertEqual(try repo.versions(of: path).count, 1, line: line)
            XCTAssertEqual(try repo.children(of: nil, at: .everything).count, 1, line: line)
        }
        try b.join(.new(sources: [a.source]))
        try assertNothing(b, "no backup in “Test” yet")
        try b.backup()
        XCTAssertNil(try b.open().noPlace())
        XCTAssertEqual(try b.open().versions(of: a.source + "/letter").count, 1)
        try c.join(.continuing(b.open().currentPlace()!.id))
        XCTAssertEqual(try c.open().versions(of: a.source + "/letter").count, 1, "it goes on as b")
        try c.backup()
        XCTAssertThrowsError(try b.backup()) { XCTAssertTrue("\($0)".contains("took over") && !"\($0)".contains("File >"), "\($0)") }
        try assertNothing(b, "took over")
        XCTAssertThrowsError(try Backup.run(b.open(), dryRun: true)) { XCTAssertTrue("\($0)".contains("took over"), "\($0)") }
        XCTAssertThrowsError(try b.open().leave()) { XCTAssertTrue("\($0)".contains("took over") && "\($0)".contains("nothing of it to delete"), "\($0)") }
        let gone = try c.open()
        gone.viewing = 99
        XCTAssertThrowsError(try gone.versions(of: a.source + "/letter"), "not those of somebody else")
    }

    /// A backup from before computers were written down.
    func testNoPlaceInAnOldBackup() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        try a.write("f", "a"); try b.write("f", "b")
        try a.create()
        try a.backup()
        let repo = try a.open()
        try repo.beginWriting { _ in }
        try repo.catalog.db.run("DELETE FROM computers")
        try repo.commit(run: nil, full: true)
        repo.finishWriting()
        a.home.setLastPlace(nil, "Test")
        XCTAssertEqual(try a.open().computers(), [])
        XCTAssertNil(try a.open().noPlace())
        try a.assertRestores()

        try b.join()
        let looking = try b.open()
        XCTAssertNotNil(try looking.noPlace())
        XCTAssertEqual(try looking.others().map(\.name), ["Test"], "it is there, and has no other name yet")
        looking.viewing = 1
        XCTAssertEqual(try looking.versions(of: a.source + "/f").count, 1)
        try b.backup()
        try a.backup()
        XCTAssertEqual(try a.open().computers().map(\.name), ["a", "b"])
        XCTAssertEqual(try a.open().currentPlace()?.id, 1)
        for m in [a, b] { try m.assertRestores() }
    }

    /// The first one never made a backup, so it isn't known which Mac it is. That is no place for one that was replaced.
    func testReplacedBeforeTheFirstBackupOfAnother() throws {
        for isFromBefore in [false, true] {
            let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s), c = try Machine("c", s)
            for m in [a, b] { try m.write("f", m.name) }
            try a.create()
            try b.join()
            try b.backup()
            try c.join(.continuing(XCTUnwrap(b.open().currentPlace()).id))
            try c.backup()
            if isFromBefore { unlink(b.home.folder("Test") + "/place") }
            XCTAssertThrowsError(try b.backup()) { XCTAssertTrue("\($0)".contains("took over"), "\($0)") }
            try a.backup()
            try a.assertRestores()
            XCTAssertEqual(try a.open().computers().map(\.name), ["a", "c"])
        }
    }

    /// Somebody chose to replace a computer that is gone by then. Another one came after it.
    func testReplacingOneThatIsGone() throws {
        for isFirstKnown in [true, false] {  // nor may it take the place of one that made no backup yet
            let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s), c = try Machine("c", s), d = try Machine("d", s)
            for m in [a, b, d] { try m.write("f", m.name) }
            try a.create()
            if isFirstKnown { try a.backup() }
            try b.join()
            try b.backup()
            let id = try XCTUnwrap(b.open().currentPlace()).id
            try c.join(.continuing(id))
            try b.open().leave()
            try d.join()
            try d.backup()
            XCTAssertGreaterThan(try XCTUnwrap(d.open().currentPlace()).id, id)
            XCTAssertThrowsError(try c.backup()) { XCTAssertTrue("\($0)".contains("isn't in “Test” any more"), "\($0)") }
            XCTAssertEqual(try d.backup().unchangedFiles, 1)
            for m in [a, d] { try m.backup(); try m.assertRestores() }
        }
    }

    /// A cleanup adds what waits here first, and has to say when that didn't work, also when there is nothing to clean up.
    func testCleanupWithDamagedWaitingData() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        try a.create()
        try a.backup()
        try b.join()
        try b.backup()
        try a.backup()
        a.isAway = true
        try a.write("f", random(5000))
        try a.backup()
        a.isAway = false
        try b.write("f", "b")
        try b.backup()
        let repo = try a.open(), v = try repo.catalog.versions(where: "node=?", [.int(repo.find(a.source + "/f").node)])[0], o = try repo.catalog.object(v.chunks[0])
        try s.damage(repo.waitingFolder + "/" + DataFile.name(o.location.file), at: o.location.offset + 200)
        let r = try a.open().cleanup()
        XCTAssertEqual(r.expiredVersions, 0)
        XCTAssertTrue(r.problems.count == 1 && r.problems[0].hasPrefix("1 version that was made without the drive couldn't be added"), "\(r.problems)")
        XCTAssertEqual(r.warnings, [])
        XCTAssertEqual(a.home.cleanups("Test").last?.warnings, r.problems)
    }

    func testCleanupUsesTheSettingsOfEachComputer() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        try a.create()
        try b.join()
        for (m, keep) in [(a, 2), (b, 5)] {
            var config = try m.open().config
            config.keepVersions = keep
            try m.home.save(config)
        }
        for i in 0..<8 { for m in [a, b] { try m.write("f", "\(m.name) \(i)"); try m.backup() } }
        _ = try b.open().cleanup(minimumWaste: 0, now: Date() + 31 * 86400)
        XCTAssertEqual(try b.open().versions(of: b.source + "/f").count, 5)
        // This Mac's data files are gone from the drive, replaced by others. It finds out itself.
        try a.write("f", "after")
        XCTAssertEqual(try a.backup().changedFiles, 1)
        XCTAssertEqual(try a.open().versions(of: a.source + "/f").count, 3)
        for m in [a, b] { XCTAssertEqual(try m.open().verify().problems, []); try m.assertRestores() }
    }

    func testOnlyOneAtATime() throws {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        try a.write("f", "a"); try b.write("f", "b")
        try a.create()
        try a.backup()
        try b.join()
        try b.backup()
        let busy = try a.open()
        busy.lockBeat = 0.1
        try busy.beginWriting { _ in }
        // At work for longer than the limit, but showing it.
        Thread.sleep(forTimeInterval: 1.5)
        for _ in 0..<2 {
            let repo = try b.open()
            repo.lockExpires = 1
            XCTAssertThrowsError(try Backup.run(repo)) { XCTAssertTrue($0 is Repository.Busy && "\($0)".contains("a is using"), "\($0)") }
        }
        XCTAssertEqual(b.home.activities("Test").filter { $0.cause == .busy }.count, 1, "logged once")
        // Restoring and connecting don't have to wait.
        try b.assertRestores()
        try Machine("c", s).join()
        busy.endWriting()
        XCTAssertFalse(Disk.exists(s.destination + "/lock"))
        try b.backup()
        XCTAssertEqual(try Disk.list(s.destination).filter { $0.hasPrefix("lock") }, [])
    }

    /// A computer falls asleep in the middle, and wakes up after another one went on.
    func testAsleepWhileWriting() throws {
        for notices in [true, false] {
            for committed in [true, false] {
                let label = "notices \(notices), other one committed \(committed)"
                let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
                try a.write("f", "a"); try b.write("f", "b")
                try a.create()
                try a.backup()
                try b.join()
                try b.backup()
                try a.backup()

                let asleep = try a.open()
                asleep.lockBeat = 1000
                // With small files it needs a new one all the time.
                asleep.maxFileSize = notices ? 2 << 20 : 1 << 30
                try a.write("new", random(3_000_000))
                try asleep.beginWriting { _ in }
                let half = random(5_000_000)
                for i in 0..<4 {
                    let (h, p) = try asleep.cipher.pack(.object, half + Data([UInt8(i)]), hash: asleep.cipher.hash(half + Data([UInt8(i)])))
                    _ = try asleep.writer!.append(h, p)
                }
                try asleep.writer!.flush()
                Thread.sleep(forTimeInterval: 0.4)

                try b.write("g", random(3_000_000))
                let repo = try b.open()
                repo.lockExpires = 0.3
                if committed { XCTAssertNoThrow(try Backup.run(repo), label) } else { repo.failAfterBytes = 1000; XCTAssertThrowsError(try Backup.run(repo)); repo.endWriting() }

                // Awake again. It goes on writing, and then wants to finish.
                asleep.ignoresLostLock = !notices
                let (h, p) = try asleep.cipher.pack(.object, half, hash: asleep.cipher.hash(half))
                if notices { XCTAssertThrowsError(try asleep.writer!.append(h, p), label) } else { _ = try asleep.writer!.append(h, p) }
                if notices { XCTAssertThrowsError(try asleep.commit(run: nil), label) } else { XCTAssertNoThrow(try asleep.commit(run: nil), label) }
                asleep.endWriting()

                for m in [b, a, b, a] {
                    let r = try m.open()
                    XCTAssertEqual(try Backup.run(r).warnings, [], label)
                }
                for m in [a, b] {
                    XCTAssertEqual(try m.open().verify().problems, [], label)
                    try m.assertRestores(label)
                }
                XCTAssertEqual(try a.open().catalog.head(), try a.open().catalog.head())
                _ = try a.open().cleanup(minimumWaste: 0)
                try b.backup()
                for m in [a, b] { XCTAssertEqual(try m.open().verify().problems, [], label); try m.assertRestores(label) }
            }
        }
    }

    /// The backup is complete before its catalog is copied to the drive. Another computer can go on at any moment of that.
    func testAnotherOneCopiesTheCatalog() throws {
        var moment = 0, reached = true
        while reached {
            moment += 1
            let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s), label = "moment \(moment)"
            try a.write("f", "a"); try b.write("f", "b")
            try a.create(); try a.backup(); try b.join(); try b.backup(); try a.backup()
            try a.write("f", "new")
            let asleep = try a.open(), before = try asleep.catalog.head().sequence
            asleep.catalogCopyInterval = 0
            var looks = 0
            asleep.lookedAtLock = {
                guard let head = try? asleep.catalog.head(), head.sequence > before else { return }
                looks += 1
                guard looks == moment else { return }
                do {
                    let repo = try b.open()
                    (repo.lockExpires, repo.catalogCopyInterval) = (0, 0)
                    _ = try Backup.run(repo)
                } catch { XCTFail("\(label): \(error)") }
            }
            XCTAssertEqual(try Backup.run(asleep).warnings, [], label)
            reached = looks >= moment
            XCTAssertNil(a.home.activities("Test").last?.error, label)
            XCTAssertFalse(Disk.exists(s.destination + "/lock"), label)
            for m in [a, b] { XCTAssertEqual(try m.backup().warnings, [], label); XCTAssertEqual(try m.open().verify().problems, [], label) }
            let c = try Machine("c", s)
            try c.join()
            try c.assertRestores(label, from: a)
        }
        XCTAssertGreaterThan(moment, 3)
    }

    /// Anything can happen, to three computers.
    func testRandomComputers() throws {
        rounds(4) { round in
            let s = try Sandbox()
            let all = try ["a", "b", "c"].map { try Machine($0, s) }
            var kept: [String: [String: Set<Data>]] = [:]
            try all[0].create()
            try all[0].write("first", "first")
            try all[0].backup()
            for m in all[1...] { try m.join() }
            let pool = (0..<6).map { _ in random(Int.random(in: 1...300_000)) }  // contents they have in common
            for step in 0..<45 {
                let m = all.randomElement()!, label = "round \(round) step \(step) \(m.name)"
                for _ in 0..<Int.random(in: 0...4) {
                    let name = ["", "d/", "d/e/"].randomElement()! + "f\(Int.random(in: 0..<6))"
                    switch Int.random(in: 0..<8) {
                    case 0..<3: try? m.write(name, random(Int.random(in: 0...300_000)))
                    case 3..<6: try? m.write(name, pool.randomElement()!)
                    case 6: try? m.delete(name)
                    default: rename(m.source + "/" + name, m.source + "/f\(Int.random(in: 0..<6))")
                    }
                }
                if Int.random(in: 0..<3) == 0, try m.open().catalog.head().sequence > 0, try m.open().currentPlace() != nil { m.isAway.toggle() }
                if Int.random(in: 0..<4) == 0 {
                    // Crashes or falls asleep. Sometimes its lock stays behind.
                    let repo = try m.open()
                    repo.commitBytes = 200_000
                    switch Int.random(in: 0..<6) {
                    case 0: repo.failBeforeLocalCommit = true
                    case 1: repo.failAfterCopying = Int64.random(in: 0...800_000)
                    case 2: repo.failBeforeForgettingCopied = true
                    case 3: repo.failAfterMerging = true
                    default: repo.failAfterBytes = Int64.random(in: 0...600_000)
                    }
                    if Bool.random() { _ = try? Backup.run(repo) } else { _ = try? repo.cleanup(minimumWaste: 0) }
                    if !m.isAway, Bool.random() {
                        let lock = Repository.Lock(machine: try m.home.machineID(), host: m.name, since: Date(), token: "x", beat: 3)
                        try? JSON.encoder().encode(lock).write(to: URL(fileURLWithPath: s.destination + "/lock"))
                    }
                    repo.endWriting()
                }
                do {
                    let repo = try m.open()
                    repo.lockExpires = 0
                    let r = try Backup.run(repo)
                    XCTAssertEqual(r.offline, m.isAway, label)
                    XCTAssertEqual(r.warnings, [], label)
                } catch {
                    XCTAssertTrue(m.isAway, "\(label): \(error)")
                    continue
                }
                guard !m.isAway else { continue }
                let now = try m.versions()
                for (path, contents) in kept[m.name] ?? [:] { XCTAssertTrue(contents.isSubset(of: now[path] ?? []), "\(label): \(path) lost a version") }
                kept[m.name] = now
                try m.assertRestores(label)
                if step % 9 == 8 {
                    let repo = try m.open()
                    repo.lockExpires = 0
                    XCTAssertEqual(try repo.cleanup(minimumWaste: 0).problems, [], label)
                    XCTAssertEqual(try m.open().verify().problems, [], label)
                }
            }
            for m in all {
                if m.isAway { m.isAway = false }
                try m.backup()
            }
            for m in all {
                XCTAssertEqual(try m.open().verify().problems, [], "round \(round)")
                XCTAssertEqual(try m.open().computers().map(\.name).sorted(), ["a", "b", "c"])
                try m.assertRestores("round \(round)")
                for other in all where other.name != m.name { try m.backup(); try m.assertRestores("round \(round)", from: other) }
            }
        }
    }
}
