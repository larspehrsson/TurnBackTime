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
        XCTAssertFalse(try reading.followTheShare(onlyIfNeeded: true))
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
