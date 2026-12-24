import XCTest
@testable import TurnBackTimeCore

/// `verify` with repairing: damage in the backup, while the files are still on this Mac.
final class RepairTests: XCTestCase {
    private func version(_ s: Sandbox, _ path: String) throws -> (repo: Repository, version: VersionRow) {
        let repo = try s.open()
        return (repo, try repo.catalog.versions(where: "node=? ORDER BY id DESC", [.int(repo.find(s.source + "/" + path).node)])[0])
    }

    private func place(_ s: Sandbox, _ path: String, piece: Int = 0) throws -> Catalog.Object {
        let (repo, v) = try version(s, path)
        return try repo.catalog.object(v.chunks[piece])
    }

    private func damage(_ s: Sandbox, _ o: Catalog.Object) throws {
        try s.damage(s.destination + "/" + DataFile.name(o.location.file), at: o.location.offset + Int64(RecordHeader.size) + o.stored / 2)
    }

    private func repair(_ s: Sandbox) throws -> VerifyReport { try s.open().verify(repairing: true) }

    /// A new Mac knows it from the share only, with and without the daily copy of the catalog.
    private func assertNewMacRestores(_ s: Sandbox, file: StaticString = #filePath, line: UInt = #line) throws {
        for withCopy in [true, false] {
            try FileManager.default.removeItem(atPath: s.home.path)
            if !withCopy { unlink(s.destination + "/catalog") }
            _ = try s.connect()
            try s.assertRestores(file: file, line: line)
            XCTAssertEqual(try s.open().verify().problems, [], file: file, line: line)
        }
    }

    func testFromFilesOnThisMac() throws {
        let s = try Sandbox()
        try s.write("good", random(50_000))
        try s.write("small", random(50_000))
        try s.write("text", String(repeating: "compresses well ", count: 5000))
        try s.write("large", random(11 << 20))
        let tag = random(3000)
        _ = tag.withUnsafeBytes { setxattr(s.source + "/good", "com.example.tag", $0.baseAddress, $0.count, 0, 0) }
        _ = try s.create()
        try s.backup()
        for o in [try place(s, "small"), try place(s, "text"), try place(s, "large", piece: 1), try place(s, "large", piece: 2)] { try damage(s, o) }
        let (repo, v) = try version(s, "good")
        try damage(s, repo.catalog.object(XCTUnwrap(v.metadata)))
        let before = try Data(contentsOf: URL(fileURLWithPath: s.destination + "/data-0001"))

        let found = try s.open().verify()
        XCTAssertEqual(found.problems.count, 5)
        XCTAssertEqual(found.repaired, 0)
        XCTAssertEqual(found.affected, ["good", "large", "small", "text"].map { s.source + "/" + $0 })
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: s.destination + "/data-0001")), before, "only looks, unless asked")

        let r = try repair(s)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(r.affected, [])
        XCTAssertEqual(r.repaired, 5)
        XCTAssertNil(r.repairError)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: s.destination + "/data-0001")).prefix(before.count), before, "nothing is overwritten")
        XCTAssertFalse(Disk.exists(s.destination + "/lock"))
        XCTAssertEqual(try s.open().verify().problems, [])
        try s.assertRestores()

        let size = try Disk.status(s.destination + "/data-0001").st_size
        XCTAssertEqual(try repair(s).repaired, 0)
        XCTAssertEqual(try Disk.status(s.destination + "/data-0001").st_size, size, "nothing to do")
        try assertNewMacRestores(s)
        try s.write("small", random(50_000))
        try s.backup()
        try s.assertRestores()
    }

    func testOnlyWithTheSameContents() throws {
        let s = try Sandbox()
        let old = random(50_000)
        try s.write("changed", old)
        try s.write("gone", random(50_000))
        try s.write("same", random(50_000))
        _ = try s.create()
        try s.backup()
        for name in ["changed", "gone", "same"] { try damage(s, place(s, name)) }
        try s.write("changed", random(50_000))
        try s.delete("gone")
        for _ in 0..<2 {
            let r = try repair(s)
            XCTAssertEqual(r.affected, [s.source + "/changed", s.source + "/gone"])
            XCTAssertEqual(r.problems.count, 2)
            XCTAssertNil(r.repairError)
            XCTAssertEqual(try s.restore("same").1.failures, [])
            try s.backup()
        }
        // The old version of a file that has a new one by now, when somebody puts it back.
        try s.write("changed", old)
        let r = try repair(s)
        XCTAssertEqual(r.repaired, 1)
        XCTAssertEqual(r.affected, [s.source + "/gone"])
    }

    /// Not even the file itself is needed when another one has the same contents.
    func testFromAnotherFile() throws {
        let s = try Sandbox()
        let data = random(50_000)
        try s.write("a", data)
        try s.write("b", data)
        _ = try s.create()
        try s.backup()
        try damage(s, place(s, "a"))
        try s.delete("a")
        XCTAssertEqual(try repair(s).problems, [])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: s.restore("a").0)), data)
    }

    func testMissingDataFile() throws {
        let s = try Sandbox()
        s.maxFileSize = 2 << 20
        for i in 0..<8 { try s.write("file\(i)", random(700_000)) }
        _ = try s.create()
        try s.backup()
        XCTAssertGreaterThan(try s.dataFiles().count, 3)
        unlink(s.destination + "/data-0002")
        XCTAssertFalse(try s.open().verify().problems.isEmpty)
        let r = try repair(s)
        XCTAssertEqual(r.problems, [])
        XCTAssertGreaterThan(r.repaired, 1)
        try s.assertRestores()
        try assertNewMacRestores(s)
    }

    func testDamagedLists() throws {
        let s = try Sandbox()
        _ = try s.create()
        var middle: Location?
        for i in 0..<5 {
            try s.write("file\(i)", random(30_000))
            try s.backup()
            if i == 2 { middle = try s.open().catalog.head().commit }
        }
        try s.damage(s.destination + "/data-0001", at: middle!.offset + 80)
        try damage(s, place(s, "file4"))
        let r = try repair(s)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(r.repaired, 2)
        try s.assertRestores()
        try assertNewMacRestores(s)
    }

    /// Something on the way went wrong, and not on the drive.
    func testReadableTheSecondTime() throws {
        let s = try Sandbox()
        try s.write("a", random(50_000))
        try s.write("b", random(50_000))
        _ = try s.create()
        try s.backup()
        let o = try place(s, "a"), size = try Disk.status(s.destination + "/data-0001").st_size
        try damage(s, o)
        var notes: [String] = []
        let r = try s.open().verify(repairing: true, log: { notes.append($0) }) {
            if $0.checked == 2 { try? self.damage(s, o) }  // the same again undoes it
        }
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(r.repaired, 0)
        XCTAssertEqual(notes.filter { $0.contains("could be read now") }.count, 1, "\(notes)")
        XCTAssertEqual(try Disk.status(s.destination + "/data-0001").st_size, size)
        try s.assertRestores()
    }

    func testCrash() throws {
        for crash in 0..<3 {
            let s = try Sandbox()
            for i in 0..<4 { try s.write("file\(i)", random(3 << 20)) }
            _ = try s.create()
            try s.backup()
            for i in 0..<3 { try damage(s, place(s, "file\(i)")) }
            let repo = try s.open()
            switch crash {
            case 0: repo.failBeforeLocalCommit = true
            case 1: repo.failAfterBytes = 0
            default: (repo.commitBytes, repo.failAfterBytes) = (1, 5 << 20)  // some of it was done
            }
            let r = try repo.verify(repairing: true)
            XCTAssertNotNil(r.repairError)
            XCTAssertEqual(r.problems.count + r.repaired, 3)
            XCTAssertEqual(r.repaired, crash == 2 ? 1 : 0)
            XCTAssertEqual(r.affected.count, r.problems.count)
            let again = try repair(s)
            XCTAssertEqual(again.problems, [], "crash \(crash)")
            XCTAssertNil(again.repairError)
            try s.assertRestores("crash \(crash)")
            try assertNewMacRestores(s)
        }
    }

    /// Cleanup leaves a data file with damage in it alone. After the repair there is nothing it has to stay for.
    func testCleanupAfterwards() throws {
        let s = try Sandbox()
        s.maxFileSize = 2 << 20
        s.config.keepVersions = 1
        try s.write("steady", random(300_000))
        _ = try s.create()
        for _ in 0..<4 { try s.write("busy", random(1_000_000)); try s.backup() }
        try damage(s, place(s, "steady"))
        let later = Date() + 31 * 86400
        XCTAssertEqual(try s.open().cleanup(minimumWaste: 0, now: later).problems.count, 1)
        XCTAssertTrue(try s.dataFiles().contains("data-0001"))
        XCTAssertEqual(try repair(s).problems, [])
        XCTAssertEqual(try s.open().cleanup(minimumWaste: 0, now: later).problems, [])
        XCTAssertFalse(try s.dataFiles().contains("data-0001"))
        try s.assertRestores()
        try assertNewMacRestores(s)
    }

    /// Everybody repairs what they have, and the others find it in its new place.
    func testOtherComputers() throws {
        let s = try Sandbox(), a = try SharingTests.Machine("a", s), b = try SharingTests.Machine("b", s)
        let common = random(600_000)
        try a.write("common", common)
        try a.write("only a", random(600_000))
        try a.create()
        try a.backup()
        try b.join()
        try b.write("only b", random(600_000))
        try b.write("here too", common)
        try b.backup()
        try a.backup()
        let repo = try a.open()
        try repo.catalog.db.query("SELECT id,hash,file,offset,stored,raw FROM objects WHERE raw=600000", [], Catalog.object).forEach { try damage(s, $0) }

        let first = try b.open().verify(repairing: true)
        XCTAssertEqual(first.repaired, 2)
        XCTAssertEqual(first.affected, ["a: \(a.source)/only a"])
        let second = try a.open().verify(repairing: true)
        XCTAssertEqual(second.problems, [], "what b repaired is found where it is now")
        XCTAssertEqual(second.repaired, 1)
        try b.backup()
        for m in [a, b] {
            XCTAssertEqual(try m.open().verify().problems, [])
            try m.assertRestores()
        }
        try a.assertRestores(from: b)
    }

    func testBusy() throws {
        let s = try Sandbox()
        try s.write("a", random(50_000))
        _ = try s.create()
        try s.backup()
        try damage(s, place(s, "a"))
        try s.write("b", random(50_000))
        let other = try s.open(), repo = try s.open()
        try other.openShare()
        try other.lock()
        repo.repairWait = 0.01
        var said: [String] = []
        let r = try repo.verify(repairing: true, log: { line in
            said.append(line)
            // The other one goes on for a while, and then there is a backup too.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                other.unlock()
                _ = try? s.backup()
            }
        })
        XCTAssertEqual(said.filter { $0.contains("already being used") }.count, 1, "\(said)")
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(r.repaired, 1)
        XCTAssertNil(r.repairError)
        try s.backup()
        XCTAssertEqual(try s.open().verify().problems, [])
        try s.assertRestores()
    }

    /// While it waits for another computer, this Mac isn't locked.
    func testBusyOnAnotherComputer() throws {
        let s = try Sandbox(), a = try SharingTests.Machine("a", s), b = try SharingTests.Machine("b", s)
        try a.write("a", random(600_000))
        try a.create()
        try a.backup()
        try b.join()
        let o = try a.open().catalog.db.query("SELECT id,hash,file,offset,stored,raw FROM objects WHERE raw=600000", [], Catalog.object)[0]
        try damage(s, o)
        let other = try b.open(), repo = try a.open()
        try other.beginWriting { _ in }
        repo.repairWait = 0.3
        var said: [String] = [], isFree = false
        let r = try repo.verify(repairing: true, log: { line in
            said.append(line)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                let lock = try? File(a.home.folder("Test") + "/lock", O_RDWR)
                isFree = lock.map { flock($0.fd, LOCK_EX | LOCK_NB) == 0 } ?? false
                other.endWriting()
            }
        })
        XCTAssertEqual(said.filter { $0.contains("b is using the backup") }.count, 1, "\(said)")
        XCTAssertTrue(isFree)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(r.repaired, 1)
        try a.assertRestores()
    }

    /// What was found isn't lost when it can't be repaired.
    func testDriveGoneWhileWaiting() throws {
        let s = try Sandbox()
        try s.write("a", random(50_000))
        _ = try s.create()
        try s.backup()
        try damage(s, place(s, "a"))
        let other = try s.open(), repo = try s.open()
        try other.openShare()
        try other.lock()
        repo.repairWait = 0.01
        let r = try repo.verify(repairing: true, log: { _ in try? FileManager.default.moveItem(atPath: s.destination, toPath: s.destination + "-away") })
        XCTAssertEqual(r.problems.count, 1)
        XCTAssertEqual(r.affected.count, 1)
        XCTAssertNotNil(r.repairError)
    }

    /// Damage anywhere. What is on this Mac can be restored afterwards, whatever it was.
    func testRandomDamage() throws {
        rounds(12) { round in
            let s = try Sandbox()
            s.maxFileSize = 3 << 20
            _ = try s.create()
            for _ in 0..<4 {
                for _ in 0..<5 { try s.write("f\(Int.random(in: 0..<8))", random(Int.random(in: 0..<900_000))) }
                try s.backup()
            }
            let files = try s.dataFiles(), end = try s.open().catalog.head().end
            for _ in 0..<Int.random(in: 1...6) {
                let name = files.randomElement()!, path = s.destination + "/" + name
                // The last trailer is how the end of the backup is found.
                let size = DataFile.number(name) == end.file ? end.offset - Int64(Trailer.size) : try Disk.status(path).st_size
                try s.damage(path, at: .random(in: DataFile.headerSize..<size))
            }
            let r = try s.open().verify(repairing: true)
            XCTAssertNil(r.repairError, "round \(round)")
            try s.assertRestores("round \(round)")
            XCTAssertEqual(try s.open().verify().problems.count, r.problems.count, "round \(round)")
            try FileManager.default.removeItem(atPath: s.home.path)
            unlink(s.destination + "/catalog")
            _ = try s.connect()
            try s.assertRestores("round \(round), new Mac")
        }
    }
}
