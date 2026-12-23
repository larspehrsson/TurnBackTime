import XCTest
@testable import TurnBackTimeCore

/// Deleting something from the backup that is no longer on the Mac.
final class PurgeTests: XCTestCase {
    private func names(_ repo: Repository, _ path: String) throws -> [String] { try repo.list(path).map(\.name) }

    func testDeletedFolder() throws {
        let s = try Sandbox()
        s.maxFileSize = 4 << 20
        let common = random(700_000)
        try s.write("keep", common)
        try s.write("old/same", common)
        for i in 0..<6 { try s.write("old/sub/\(i)", random(2_000_000)) }
        try s.write("old/empty/x", "x")
        try s.write("changing", "1")
        _ = try s.create()
        try s.backup()
        try s.write("changing", "2")
        try s.write("old/same", "other")
        try s.backup()
        try s.delete("old")
        try s.delete("changing")
        try s.backup()
        let path = s.source + "/old", files = try s.dataFiles()

        let plan = try s.open().cleanup(dryRun: true, purging: path)
        XCTAssertEqual(plan.purgedFiles, 8)
        XCTAssertEqual(plan.expiredVersions, 9)
        XCTAssertGreaterThan(plan.purgedBytes, 12_000_000)
        XCTAssertLessThan(plan.purgedBytes, 12_100_000, "without what “keep” uses too")
        XCTAssertEqual(try s.dataFiles(), files)
        XCTAssertEqual(try names(s.open(), s.source), ["changing", "keep", "old"], "nothing happened yet")

        // Everything else is too old to be kept, but that isn't what was asked.
        let r = try s.open().cleanup(purging: path, minimumWaste: 0, now: Date() + 1000 * 86400)
        XCTAssertEqual(r.problems, [])
        XCTAssertEqual(r.expiredVersions, 9)
        XCTAssertLessThan(r.bytesAfter, r.bytesBefore - 8_000_000)
        XCTAssertThrowsError(try s.open().list(path))
        XCTAssertEqual(try s.open().versions(of: s.source + "/changing").count, 2)
        XCTAssertEqual(try s.open().verify().problems, [])
        try s.assertRestores()
        for useCopy in [true, false] {
            try FileManager.default.removeItem(atPath: s.home.path)
            if !useCopy { unlink(s.destination + "/catalog") }
            _ = try s.connect()
            XCTAssertEqual(try names(s.open(), s.source), ["changing", "keep"])
        }

        // It can come back, and be backed up like anything else.
        try s.write("old/same", common)
        try s.write("old/sub/0", "back")
        XCTAssertEqual(try s.backup().newFiles, 2)
        XCTAssertEqual(try s.open().versions(of: path + "/sub/0").count, 1)
        try s.assertRestores()
    }

    func testOnlyWhatIsDeleted() throws {
        let s = try Sandbox()
        try s.write("folder/here", "1")
        try s.write("folder/gone", "1")
        _ = try s.create()
        try s.backup()
        try s.delete("folder/gone")
        try s.backup()
        let before = try s.open().catalog.head()
        for path in [s.source + "/folder", s.source + "/folder/here", s.source, s.root, "/", s.source + "/never"] {
            for dry in [true, false] { XCTAssertThrowsError(try s.open().cleanup(dryRun: dry, purging: path), path) }
        }
        XCTAssertEqual(try s.open().catalog.head().sequence, before.sequence, "nothing was written")
        XCTAssertEqual(try s.open().cleanup(purging: s.source + "/folder/gone").expiredVersions, 1)
        XCTAssertEqual(try names(s.open(), s.source + "/folder"), ["here"])
        // Between the question and the answer, it can have come back.
        try s.write("folder/gone", "2")
        try s.backup()
        XCTAssertThrowsError(try s.open().cleanup(purging: s.source + "/folder/gone"))
        try s.assertRestores()
    }

    /// The old name of a renamed folder looks deleted. The files under the new name need its contents.
    func testOldNameOfARenamedFolder() throws {
        let s = try Sandbox()
        try s.write("draft/large", random(6_000_000))
        try s.write("draft/small", "1")
        _ = try s.create()
        try s.backup()
        try s.write("draft/small", "22")
        try s.backup()
        try FileManager.default.moveItem(atPath: s.source + "/draft", toPath: s.source + "/final")
        XCTAssertEqual(try s.backup().renamedFiles, 2)
        let run = try XCTUnwrap(s.open().activity().first?.run)

        let plan = try s.open().cleanup(dryRun: true, purging: s.source + "/draft")
        XCTAssertEqual([plan.purgedFiles, plan.expiredVersions], [2, 3])
        XCTAssertLessThan(plan.purgedBytes, 500, "only the first version of the small one")
        XCTAssertEqual(try s.open().cleanup(purging: s.source + "/draft", minimumWaste: 0).problems, [])
        XCTAssertEqual(try names(s.open(), s.source), ["final"])
        XCTAssertEqual(try s.open().verify().problems, [])
        try s.assertRestores()
        XCTAssertEqual(try s.open().changes(in: run).counts, [.new: 2], "what they were before isn't known any more")
        XCTAssertEqual(try s.backup().unchangedFiles, 2)
    }

    func testCrash() throws {
        for crash in [0, 1] {
            let s = try Sandbox()
            s.maxFileSize = 4 << 20
            _ = try s.create()
            for i in 0..<4 { try s.write("steady\(i)", random(400_000)); try s.write("old/\(i)", random(1_500_000)); try s.backup() }
            try s.delete("old")
            try s.backup()
            let repo = try s.open()
            if crash == 0 { repo.failBeforeLocalCommit = true } else { repo.failAfterBytes = 100_000 }
            XCTAssertThrowsError(try repo.cleanup(purging: s.source + "/old", minimumWaste: 0))
            repo.endWriting()
            XCTAssertEqual(try s.open().verify().problems, [])
            try s.backup()
            try s.assertRestores()
            if try names(s.open(), s.source).contains("old") {
                XCTAssertEqual(try s.restore("old").1.failures, [], "either all of it is there, or nothing")
                _ = try s.open().cleanup(purging: s.source + "/old", minimumWaste: 0)
            }
            XCTAssertFalse(try names(s.open(), s.source).contains("old"))
            XCTAssertEqual(try s.open().verify().problems, [])
            try s.assertRestores()
        }
    }

    /// The other computer keeps what it has, also when it has the same contents, or was away.
    func testOtherComputers() throws {
        let s = try Sandbox(), a = try SharingTests.Machine("a", s), b = try SharingTests.Machine("b", s)
        let both = random(3_000_000), later = random(3_000_000)
        try a.write("old/both", both)
        try a.write("old/later", later)
        try a.write("old/a", random(3_000_000))
        try a.write("steady", "a")
        try a.create()
        try a.backup()
        try b.write("old/both", both)
        try b.join()
        try b.backup()
        try b.delete("old")
        try b.backup()
        try b.write("again", both)
        try b.backup()

        b.isAway = true
        try b.write("offline", later)  // so far only among what the other one is about to delete
        try b.backup()

        try a.delete("old")
        try a.backup()
        let r = try a.open().cleanup(purging: a.source + "/old", minimumWaste: 0)
        XCTAssertEqual(r.problems, [])
        XCTAssertGreaterThan(r.bytesBefore - r.bytesAfter, 3_000_000)
        XCTAssertThrowsError(try a.open().list(a.source + "/old"))
        let repo = try a.open()
        repo.viewing = try repo.computers().first { $0.name == "b" }?.id
        XCTAssertThrowsError(try repo.cleanup(purging: b.source + "/old"), "it isn't from this Mac")

        b.isAway = false
        // What it counted on is gone. It says so, and reads the file again.
        XCTAssertEqual(try b.backup().warnings, ["1 version that was made without the drive couldn't be added to the backup, because part of the data is gone"])
        XCTAssertEqual(try b.open().versions(of: b.source + "/offline").count, 1)
        XCTAssertEqual(try b.backup().warnings, [])
        XCTAssertEqual(try b.open().list(b.source + "/old").map(\.name), ["both"])
        XCTAssertEqual(try b.open().verify().problems, [])
        try b.assertRestores()
        try a.backup()
        try a.assertRestores()
        try a.assertRestores(from: b)
    }
}
