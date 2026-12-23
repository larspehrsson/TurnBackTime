import XCTest
@testable import TurnBackTimeCore

/// What someone can do who can change the files of a backup, or what else goes wrong there.
final class SecurityTests: XCTestCase {
    func testNamesCantLeadOutOfTheFolder() throws {
        for name in ["../escaped", "..", "sub/../../escaped", "/escaped", ".", ""] {
            let s = try Sandbox()
            try s.write("dir/file", "contents")
            _ = try s.create()
            try s.backup()
            let repo = try s.open(), before = try s.names(s.root)
            for (what, id) in [("file", try repo.find(s.source + "/dir/file").node), ("folder", try repo.find(s.source + "/dir").node)] {
                try repo.catalog.db.script("BEGIN")
                try repo.catalog.db.run("UPDATE nodes SET name=? WHERE id=?", [.text(name), .int(id)])
                let to = s.root + "/restored"
                let report = try? Restore.run(repo, path: s.source, to: to)
                XCTAssertNotEqual(report?.failures ?? ["thrown"], [], "\(what) \(name)")
                try? FileManager.default.removeItem(atPath: to)
                XCTAssertEqual(try s.names(s.root), before, "\(what) \(name)")
                try repo.catalog.db.script("ROLLBACK")
            }
            XCTAssertThrowsError(try repo.catalog.apply(Entry(node: .init(id: 99, parent: 0, name: name))), name)
        }
    }

    func testCatalogWithWrongNamesOrViewsIsRefused() throws {
        for change in ["UPDATE nodes SET name='../x' WHERE name='file'", "ALTER TABLE runs RENAME TO other; CREATE VIEW runs AS SELECT * FROM other",
                       "CREATE TRIGGER t AFTER INSERT ON meta BEGIN DELETE FROM nodes; END", "CREATE /**/ VIRTUAL TABLE v USING fts5(x)",
                       "UPDATE nodes SET name='a' || char(0) || 'b' WHERE name='file'", "UPDATE nodes SET parent=id WHERE name='file'",
                       "UPDATE nodes SET parent=(SELECT max(id) FROM nodes) WHERE id=(SELECT max(id)-1 FROM nodes)"] {
            let s = try Sandbox()
            s.password = nil
            try s.write("file", "contents")
            _ = try s.create()
            try s.backup()
            let copy = s.destination + "/catalog", plain = s.root + "/plain"
            try Zstd.decompressFile(from: copy, to: plain)
            do { try Database(path: plain).script("PRAGMA journal_mode=DELETE; " + change) }
            try Zstd.compressFile(from: plain, to: copy)
            try s.open().rebuild()  // from the lists instead
            try s.assertRestores(change)
        }
    }

    func testAnotherBackupInItsPlaceIsRefused() throws {
        for password in ["correct hørse", nil] {
            let s = try Sandbox()
            s.password = password
            try s.write("file", "contents")
            _ = try s.create()
            // One that was used before, so its key is still known.
            let old = s.root + "/old"
            try s.backup()
            try s.open().forget()
            try FileManager.default.moveItem(atPath: s.destination, toPath: old)
            _ = try s.create()
            try s.backup()
            try s.backup()
            let head = try s.open().catalog.head()
            try FileManager.default.moveItem(atPath: s.destination, toPath: s.root + "/ours")
            try FileManager.default.copyItem(atPath: old, toPath: s.destination)
            let before = try s.sizes(s.destination)
            XCTAssertThrowsError(try s.backup()) { XCTAssertTrue("\($0)".contains("another backup"), "\($0)") }
            XCTAssertThrowsError(try s.open().rebuild())
            XCTAssertEqual(try s.sizes(s.destination), before, "nothing was written to it")
            XCTAssertEqual(try s.open().catalog.head(), head)
            try FileManager.default.removeItem(atPath: s.destination)
            try FileManager.default.moveItem(atPath: s.root + "/ours", toPath: s.destination)
            try s.backup()
            try s.assertRestores()
            // Connecting to the other one is a choice, also after that stopped halfway before.
            try s.open().forget()
            _ = try s.connect()
        }
    }

    /// Only the time and the place of a trailer are checked without the key.
    func testForgedTrailerIsNotFollowed() throws {
        let s = try Sandbox()
        try s.write("file", "one")
        _ = try s.create()
        try s.backup()
        let first = try s.open().catalog.head()
        try s.write("file", "second")
        try s.backup()
        let repo = try s.open(), head = try repo.catalog.head(), data = s.destination + "/data-0001"
        try s.damage(data, at: head.end.offset - 10)
        try repo.openShare()
        do {
            let f = try File(data, O_RDWR)
            _ = lseek(f.fd, 0, SEEK_END)
            try f.write(Trailer(repository: repo.info.id, sequence: 99, commitOffset: first.commit.offset, ownOffset: head.end.offset).encoded())
        }
        let before = try s.sizes(s.destination)
        XCTAssertThrowsError(try s.backup())
        XCTAssertEqual(try s.sizes(s.destination), before)
        XCTAssertEqual(try s.open().catalog.head(), head)
    }

    /// A list that can't be read is left out only when someone asks to go on without it.
    func testNothingIsLeftOutByItself() throws {
        let s = try Sandbox(), a = try SharingTests.Machine("a", s), b = try SharingTests.Machine("b", s)
        try a.write("file", random(3 << 20))
        try a.create()
        try a.backup()
        try b.join()
        for i in 0..<4 { try b.write("big", random(3 << 20)); try b.write("small\(i)", "\(i)"); try b.backup() }
        var config = try b.open().config
        (config.keepVersions, config.keepDays) = (1, 0)
        try b.home.save(config)
        XCTAssertGreaterThan(try b.open().cleanup(minimumWaste: 0, now: Date() + 86400).rewrittenFiles, 0)
        var middle: Location?
        for i in 5..<8 {
            try b.write("small\(i)", "\(i)")
            try b.backup()
            if i == 6 { middle = try b.open().catalog.head().commit }
        }
        unlink(s.destination + "/catalog")
        try s.damage(s.destination + "/" + DataFile.name(middle!.file), at: middle!.offset + 80)
        let head = try a.open().catalog.head(), before = try s.sizes(s.destination)
        XCTAssertThrowsError(try a.backup()) { XCTAssertTrue("\($0)".contains("rebuild"), "\($0)") }
        XCTAssertEqual(try s.sizes(s.destination), before)
        XCTAssertEqual(try a.open().catalog.head(), head, "what this Mac knows stays")
        try a.open().rebuild()
        try a.backup()
        try a.assertRestores()
    }

    func testNothingPointsToWhatWasInALostList() throws {
        let s = try Sandbox()
        s.config.followLinks = true
        try s.write("first", "1")
        _ = try s.create()
        try s.backup()
        try s.write("folder/deep/file", "2")
        symlink("nowhere", s.source + "/folder/deep/link")
        try s.backup()
        let lost = try s.open().catalog.head().commit
        try s.write("folder/deep/later", "3")
        symlink("nowhere", s.source + "/folder/deep/link2")
        try s.backup()
        try s.damage(s.destination + "/data-0001", at: lost.offset + 80)
        unlink(s.destination + "/catalog")
        try s.open().rebuild()
        let repo = try s.open()
        XCTAssertEqual(try repo.catalog.db.number("SELECT count(*) FROM nodes WHERE parent NOT IN (SELECT id FROM nodes) AND parent NOT IN (0, -1)"), 0)
        XCTAssertEqual(try repo.catalog.db.number("SELECT count(*) FROM versions WHERE node NOT IN (SELECT id FROM nodes)"), 0)
        try s.backup()
        try s.backup()
        try s.assertRestores()
    }

    func testNothingCanBeInsideItself() throws {
        let s = try Sandbox()
        _ = try s.create()
        let catalog = try s.open().catalog
        try catalog.apply(Entry(node: .init(id: 10, parent: 0, name: "a")))
        try catalog.apply(Entry(node: .init(id: 11, parent: 10, name: "b")))
        for (id, parent) in [(10, 11), (10, 10), (0, -1), (-1, -2)] as [(Int64, Int64)] {
            XCTAssertThrowsError(try catalog.apply(Entry(node: .init(id: id, parent: parent, name: "x"))), "\(id) in \(parent)")
        }
    }

    func testCatalogThatFillsTheDisk() throws {
        let s = try Sandbox(), plain = s.root + "/plain", packed = s.root + "/packed", out = s.root + "/out"
        let f = try File(plain, O_WRONLY | O_CREAT)
        for _ in 0..<100 { try f.write(Data(count: 1 << 20)) }
        try Zstd.compressFile(from: plain, to: packed)
        XCTAssertThrowsError(try Zstd.decompressFile(from: packed, to: out))
        XCTAssertLessThanOrEqual(try Disk.status(out).st_size, 80 << 20)
        try Zstd.decompressFile(from: packed, to: out, limit: 100 << 20)
        XCTAssertEqual(try Disk.status(out).st_size, 100 << 20, "also when it ends with a full buffer")
    }

    func testTrailerWithTheHighestNumber() {
        let id = UUID()
        func read(_ sequence: Int64) -> Trailer? { Trailer(Trailer(repository: id, sequence: sequence, commitOffset: 1, ownOffset: 2).encoded(), repository: id, at: 2) }
        XCTAssertEqual(read(7)?.sequence, 7)
        XCTAssertNil(read(.max))
        XCTAssertNil(read(-1))
    }

    /// A new Mac doesn't know what is missing, and its next backup would make that so for all of them.
    func testConnectingToADamagedBackupAsksFirst() throws {
        let s = try Sandbox()
        try s.write("first", "1")
        _ = try s.create()
        try s.backup()
        try s.write("second", "2")
        try s.backup()
        let lost = try s.open().catalog.head().commit
        try s.write("third", "3")
        try s.backup()
        unlink(s.destination + "/catalog")
        try s.damage(s.destination + "/data-0001", at: lost.offset + 80)
        let home = Home(path: s.root + "/home2"), before = try s.sizes(s.destination)
        func connect(_ salvaging: Bool) throws -> Repository {
            try Repository.connect(to: s.destination, password: s.password, as: .new(sources: [s.source]), salvaging: salvaging, home: home)
        }
        XCTAssertThrowsError(try connect(false)) { XCTAssertTrue($0 is ListsUnreadable, "\($0)") }
        XCTAssertEqual(try s.sizes(s.destination), before)
        XCTAssertNoThrow(try connect(true))
    }

    /// Records are encrypted, but someone can still put an older one of the same backup in the place of another.
    func testAnOlderListInThePlaceOfAnother() throws {
        for what in ["list", "commit"] {
            let s = try Sandbox()
            _ = try s.create()
            var commits: [Location] = []
            for i in 0..<5 {
                // Each a bit larger, so that the first one fits in the place of a later one.
                for n in 0...(i * 8) { try s.write("\(i)-\(n)-" + String(repeating: "x", count: i * 9), "\(i) \(n)") }
                try s.backup()
                commits.append(try s.open().catalog.head().commit)
            }
            let repo = try s.open()
            try repo.openShare()
            let reader = repo.reader
            XCTAssertGreaterThan(try repo.checkLists(repo.reader), 4)
            let places = what == "list" ? try commits.map { try repo.readCommit(reader, $0).lists[0] } : commits
            let old = try reader.record(at: places[0], expecting: what == "list" ? .list : .commit), new = try reader.record(at: places[3], expecting: what == "list" ? .list : .commit)
            XCTAssertLessThanOrEqual(old.header.storedLength, new.header.storedLength)
            let f = try File(s.destination + "/data-0001", O_RDWR), bytes = old.header.encoded() + old.payload
            XCTAssertEqual(bytes.withUnsafeBytes { pwrite(f.fd, $0.baseAddress, $0.count, places[3].offset) }, bytes.count)

            XCTAssertThrowsError(try repo.checkLists(repo.reader), what) { XCTAssertTrue("\($0)".contains("Another list than expected"), "\($0)") }
            unlink(s.destination + "/catalog")
            let home = Home(path: s.root + "/home2")
            func connect(_ salvaging: Bool) throws { _ = try Repository.connect(to: s.destination, password: s.password, as: .new(sources: [s.source]), salvaging: salvaging, home: home) }
            XCTAssertThrowsError(try connect(false), what) { XCTAssertTrue($0 is ListsUnreadable, "\($0)") }
            XCTAssertNoThrow(try connect(true), what)
        }
    }

    /// Two computers can both have written the next commit in the same place, when one took over from the other.
    func testAnotherCommitInTheSamePlace() throws {
        let s = try Sandbox(), a = try SharingTests.Machine("a", s), b = try SharingTests.Machine("b", s)
        try a.write("file", "a")
        try a.create()
        try a.backup()
        try b.join()
        try b.write("file", "b")
        try b.backup()
        try a.backup()
        // What this Mac has isn't what was there when the next one was written.
        let catalog = try a.open().catalog, head = try catalog.head()
        XCTAssertNotNil(try catalog.headHash())
        try catalog.setHead(head, hash: String(repeating: "0", count: 64))
        try catalog.db.run("UPDATE nodes SET name='wrong' WHERE name='file'")
        try b.write("later", "b")
        try b.backup()
        try a.backup()
        XCTAssertEqual(try a.open().catalog.db.number("SELECT count(*) FROM nodes WHERE name='wrong'"), 0, "all of it is read again")
        try a.assertRestores()
        try b.assertRestores()
    }

    /// An older version doesn't write any of this, and leaves what it doesn't know as it was.
    func testTogetherWithAnOlderVersion() throws {
        let s = try Sandbox()
        _ = try s.create()
        try s.write("a", "1")
        try s.backup()
        let catalog = try s.open().catalog, head = try catalog.head()
        XCTAssertNotNil(try catalog.headHash())
        for h in [Catalog.Head(sequence: head.sequence + 1, commit: head.commit, end: head.end), .init(sequence: head.sequence, commit: .init(file: 1, offset: 5), end: head.end)] {
            try catalog.setHead(h)
            XCTAssertNil(try catalog.headHash(), "it is about another commit")
        }
        try catalog.setHead(head)
        XCTAssertNotNil(try catalog.headHash())
        let old = Data(#"{"full":false,"lists":[{"file":1,"offset":64}],"sequence":3,"time":0}"#.utf8)
        let c = try JSONDecoder().decode(Commit.self, from: old)
        XCTAssertNil(c.listHashes)
        XCTAssertNil(c.previousHash)
    }

    func testAnotherBackupBeforeTheFirstOne() throws {
        let s = try Sandbox()
        s.password = nil
        try s.write("file", "contents")
        _ = try s.create()
        let other = try Sandbox()
        other.password = nil
        _ = try other.create()
        try FileManager.default.removeItem(atPath: s.destination)
        try FileManager.default.moveItem(atPath: other.destination, toPath: s.destination)
        XCTAssertThrowsError(try s.backup()) { XCTAssertTrue("\($0)".contains("another backup"), "\($0)") }
    }

    func testLeavingWithoutFiles() throws {
        let s = try Sandbox(), a = try SharingTests.Machine("a", s), b = try SharingTests.Machine("b", s)
        try a.write("file", "a")
        try a.create()
        try a.backup()
        try b.join()
        let repo = try b.open()
        try repo.beginWriting(log: { _ in })
        try repo.commit(run: nil)
        try repo.finishWriting()
        XCTAssertEqual(try b.open().catalog.computers().count, 2)
        try b.open().leave()
        try a.backup()
        XCTAssertEqual(try a.open().catalog.computers().count, 1)
        XCTAssertEqual(try a.open().others().count, 0)
        try a.assertRestores()
    }

    /// After a crash, the number of the process can belong to the app itself, or to another of our programs.
    func testProcessWithTheSameNumber() throws {
        let s = try Sandbox()
        try s.write("file", "1")
        _ = try s.create()
        s.home.setRunning(Running(process: getpid(), started: Date(timeIntervalSinceNow: -30 * 86400)), "Test")
        XCTAssertNil(s.home.running("Test"))
        s.home.setRunning(Running(process: getpid(), started: Date()), "Test")
        XCTAssertNotNil(s.home.running("Test"))
    }

    func testConnectingTurnsNoScheduleOn() throws {
        let s = try Sandbox()
        s.config.schedule = Schedule()
        try s.write("file", "1")
        _ = try s.create()
        try s.open().forget()
        XCTAssertNil(try s.connect().config.schedule, "before the first backup")
    }

    /// Some network drives can have both ways to write "é" next to each other.
    func testNamesThatOnlyDifferInHowTheyAreWritten() throws {
        XCTAssertEqual(Backup.match(["caf\u{E9}", "cafe\u{301}"], ["cafe\u{301}", "caf\u{E9}"]), [1, 0])
        XCTAssertEqual(Backup.match(["caf\u{E9}"], ["cafe\u{301}"]), [0], "the same file, renamed")
        XCTAssertEqual(Backup.match(["caf\u{E9}", "cafe\u{301}"], ["cafe\u{301}"]), [nil, 0])
        XCTAssertEqual(Backup.match(["a", "b"], ["b", "c"]), [nil, 0])
    }
}

extension Sandbox {
    func names(_ folder: String) throws -> [String] { (FileManager.default.enumerator(atPath: folder)?.allObjects as? [String] ?? []).filter { !$0.hasPrefix("home") }.sorted() }
    /// What is in the files of a backup, apart from the lock.
    func sizes(_ folder: String) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: Disk.list(folder).filter { $0 != "lock" }.map { ($0, try Data(contentsOf: URL(fileURLWithPath: folder + "/" + $0))) })
    }
}
