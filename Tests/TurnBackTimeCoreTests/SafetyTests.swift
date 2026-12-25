import XCTest
@testable import TurnBackTimeCore

/// What happens when things go wrong.
final class SafetyTests: XCTestCase {
    func testLostConnectionAtAnyPoint() throws {
        for limit in stride(from: Int64(0), to: 48_000_000, by: 7_000_000) {
            let s = try Sandbox()
            s.maxFileSize = 16 << 20
            for i in 0..<12 { try s.write("f\(i)", random(4_000_000)) }
            try s.write("early", "x")
            _ = try s.create()
            try s.backup()
            for i in 0..<12 { try s.write("f\(i)", random(4_000_000)) }
            let repo = try s.open()
            repo.failAfterBytes = limit
            repo.commitBytes = 10 << 20
            XCTAssertThrowsError(try Backup.run(repo), "limit \(limit)")
            // What was there before is still complete.
            XCTAssertEqual(try s.open().verify().problems, [])
            let r = try s.backup()
            XCTAssertEqual(r.warnings, [])
            try s.assertRestores("limit \(limit)")
            XCTAssertEqual(try s.open().verify().problems, [])
            for i in 0..<12 { XCTAssertEqual(try s.open().versions(of: s.source + "/f\(i)").count, 2) }
        }
    }

    func testInterruptedBackupContinuesWhereItWas() throws {
        let s = try Sandbox()
        for i in 0..<30 { try s.write("f\(i)", random(10_000_000)) }
        _ = try s.create()
        let repo = try s.open()
        repo.commitBytes = 50 << 20
        repo.failAfterBytes = 220 << 20
        XCTAssertThrowsError(try Backup.run(repo))
        let rest = try s.backup()
        XCTAssertLessThan(rest.bytesStored, 200 << 20, "most of it was already saved")
        try s.assertRestores()
    }

    func testCrashBetweenShareAndMac() throws {
        let s = try Sandbox()
        try s.write("a", "1")
        _ = try s.create()
        try s.backup()
        try s.write("a", "2")
        try s.write("b", random(100_000))
        let repo = try s.open()
        repo.failBeforeLocalCommit = true
        XCTAssertThrowsError(try Backup.run(repo))
        let r = try s.backup()
        XCTAssertEqual([r.newFiles, r.changedFiles, r.unchangedFiles], [0, 0, 2], "learned from the share that it was done")
        XCTAssertEqual(try s.open().versions(of: s.source + "/a").count, 2)
        try s.assertRestores()
    }

    private func history(_ s: Sandbox) throws -> [String] {
        let r = try s.open()
        return try r.catalog.versions(where: "1 ORDER BY id", []).map { v in
            let hashes = try v.chunks.map { try r.catalog.object($0).hash.hex }
            return "\(v.id) \(try r.path(of: v.node)) \(v.createdRun) \(v.endedRun ?? 0) \(v.kind) \(v.size) \(v.mode) \(v.modified) \(v.link ?? "") \(hashes)"
        }
    }

    private func forgetMac(_ s: Sandbox) throws { try FileManager.default.removeItem(atPath: s.home.path) }

    func testNewMac() throws {
        let s = try Sandbox()
        _ = try s.create()
        for i in 0..<4 {
            try s.write("changing", "\(i)")
            try s.write("new\(i)", random(50_000))
            if i == 2 { try s.delete("new0") }
            try s.backup()
        }
        let before = try history(s)

        // With the daily copy, which is older than the newest backups.
        try forgetMac(s)
        _ = try s.connect()
        XCTAssertEqual(try history(s), before)

        // Without a usable copy.
        for damaged in [true, false] {
            try forgetMac(s)
            let copy = s.destination + "/catalog"
            if damaged { try s.damage(copy, at: Disk.status(copy).st_size / 2) } else { unlink(copy) }
            _ = try s.connect()
            XCTAssertEqual(try history(s), before)
        }
        XCTAssertEqual(try s.backup().newFiles, 0)
        try s.assertRestores()
        XCTAssertThrowsError(try s.connect(), "already here")
    }

    func testNewMacAfterInterruptedBackup() throws {
        let s = try Sandbox()
        s.maxFileSize = 16 << 20
        try s.write("a", "a")
        _ = try s.create()
        try s.backup()
        for i in 0..<10 { try s.write("f\(i)", random(4_000_000)) }
        let repo = try s.open()
        repo.failAfterBytes = 30_000_000
        XCTAssertThrowsError(try Backup.run(repo))
        try forgetMac(s)
        unlink(s.destination + "/catalog")
        unlink(s.destination + "/lock")
        _ = try s.connect()
        XCTAssertEqual(try s.open().summary().files, 1)
        try s.backup()
        try s.assertRestores()
    }

    func testDamagedListInTheMiddle() throws {
        let s = try Sandbox()
        _ = try s.create()
        var middle: Location?
        for i in 0..<5 {
            try s.write("file\(i)", random(30_000))
            try s.backup()
            if i == 2 { middle = try s.open().catalog.head().commit }
        }
        try s.damage(s.destination + "/data-0001", at: middle!.offset + 80)
        XCTAssertFalse(try s.open().verify().problems.isEmpty)
        try forgetMac(s)
        unlink(s.destination + "/catalog")
        XCTAssertThrowsError(try s.connect()) { XCTAssertTrue($0 is ListsUnreadable, "\($0)") }
        _ = try Repository.connect(to: s.destination, password: s.password, salvaging: true, home: s.home)
        for i in [0, 1, 3, 4] {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: s.restore("file\(i)").0)), try Data(contentsOf: URL(fileURLWithPath: s.source + "/file\(i)")))
        }
        // The next backup writes a complete list, so the damage no longer matters.
        try s.backup()
        try s.assertRestores()
        try forgetMac(s)
        unlink(s.destination + "/catalog")
        _ = try s.connect()
        try s.assertRestores()
        XCTAssertEqual(try s.open().verify().problems, [])
    }

    /// The damaged list said that the first version ended, and has the second one. The first and the third aren't damaged.
    func testDamagedListTakesNothingElse() throws {
        for what in ["list", "commit"] {
            let s = try Sandbox()
            try s.write("f", "one"); try s.write("other", "1")
            _ = try s.create()
            try s.backup()
            let first = try s.open().versions(of: s.source + "/f")[0]
            try s.write("f", "two"); try s.write("folder/new", "n"); try s.backup()
            let repo = try s.open(), head = try repo.catalog.head().commit
            try repo.openShare()
            let place = try what == "commit" ? head : repo.readCommit(repo.reader, head).lists[0]
            try s.write("f", "three"); try s.write("folder/new", "newer"); try s.backup()
            try s.damage(s.destination + "/data-0001", at: place.offset + 70)
            try forgetMac(s)
            unlink(s.destination + "/catalog")
            let new = try Repository.connect(to: s.destination, password: s.password, salvaging: true, home: s.home)
            XCTAssertTrue(new.warnings.joined().hasPrefix("1 list of the backup couldn't be read, so the versions in it are left out"), "\(new.warnings)")
            let versions = try new.versions(of: s.source + "/f")
            XCTAssertEqual(versions.map(\.isCurrent), [true, false], what)
            XCTAssertEqual(versions.last?.backedUp, first.backedUp)
            for (v, text) in zip(versions, ["three", "one"]) {
                let to = s.root + "/restored-\(what)-\(v.id)"
                XCTAssertEqual(try Restore.run(s.open(), path: s.source + "/f", selection: .version(v.id), to: to).failures, [])
                XCTAssertEqual(try String(contentsOfFile: to + "/f", encoding: .utf8), text)
            }
            try s.backup()
            XCTAssertEqual(try s.open().versions(of: s.source + "/f").count, 2, "also in the next complete list")
            XCTAssertEqual(try s.open().verify().problems, [])
            try s.assertRestores()
        }
    }

    func testDamageIsFoundAndNeverRestored() throws {
        let s = try Sandbox()
        try s.write("good", random(50_000))
        try s.write("bad", random(50_000))
        _ = try s.create()
        try s.backup()
        let repo = try s.open()
        let v = try repo.catalog.versions(where: "node=?", [.int(repo.find(s.source + "/bad").node)])[0]
        try s.damage(s.destination + "/data-0001", at: repo.catalog.object(v.chunks[0]).location.offset + 5000)
        let r = try s.open().verify()
        XCTAssertEqual(r.problems.count, 1)
        XCTAssertEqual(r.affected, [s.source + "/bad"])
        let (path, report) = try s.restore()
        XCTAssertEqual(report.failures.count, 1)
        XCTAssertEqual(report.restored, 1)
        XCTAssertEqual(try Disk.list(path), ["good"])
    }

    func testCleanup() throws {
        let s = try Sandbox()
        s.maxFileSize = 4 << 20
        s.config.keepVersions = 2
        try s.write("steady", random(300_000))
        try s.write("gone", random(3_000_000))
        _ = try s.create()
        for _ in 0..<8 { try s.write("busy", random(2_000_000)); try s.backup() }
        try s.delete("gone")
        try s.backup()
        let day = 86400.0

        // Too early: everything is less than 30 days old.
        XCTAssertEqual(try s.open().cleanup(minimumWaste: 0).expiredVersions, 0)
        let before = try s.dataFiles()
        let dry = try s.open().cleanup(dryRun: true, minimumWaste: 0, now: Date() + 31 * day)
        XCTAssertEqual(dry.expiredVersions, 6)
        XCTAssertGreaterThan(dry.rewrittenFiles, 0)
        XCTAssertEqual(try s.dataFiles(), before)

        let r = try s.open().cleanup(minimumWaste: 0, now: Date() + 31 * day)
        XCTAssertEqual(r.expiredVersions, 6)
        XCTAssertEqual(r.problems, [])
        XCTAssertLessThan(r.bytesAfter, r.bytesBefore / 2)
        XCTAssertEqual(try s.open().versions(of: s.source + "/busy").count, 2)
        XCTAssertEqual(try s.restore("gone").1.restored, 1, "deleted files are kept longer")
        XCTAssertEqual(try s.open().verify().problems, [])
        try s.assertRestores()

        XCTAssertEqual(try s.open().cleanup(minimumWaste: 0, now: Date() + 181 * day).expiredVersions, 1)
        XCTAssertThrowsError(try s.restore("gone"))
        try s.write("busy", "more")
        try s.backup()
        let expected = try history(s)
        for useCopy in [true, false] {
            try forgetMac(s)
            if !useCopy { unlink(s.destination + "/catalog") }
            _ = try s.connect()
            XCTAssertEqual(try history(s), expected)
        }
        try s.assertRestores()
    }

    func testCrashDuringCleanup() throws {
        for crash in [0, 1] {
            let s = try Sandbox()
            s.maxFileSize = 4 << 20
            s.config.keepVersions = 1
            try s.write("steady", random(300_000))
            _ = try s.create()
            for _ in 0..<6 { try s.write("busy", random(2_000_000)); try s.backup() }
            let later = Date() + 31 * 86400
            let repo = try s.open()
            if crash == 0 { repo.failBeforeLocalCommit = true } else { repo.failAfterBytes = 100_000 }
            XCTAssertThrowsError(try repo.cleanup(minimumWaste: 0, now: later))
            XCTAssertEqual(try s.open().verify().problems, [], "the old data is still there")
            try s.assertRestores()
            try s.backup()
            try s.assertRestores()
            let r = try s.open().cleanup(minimumWaste: 0, now: later)
            XCTAssertLessThan(r.bytesAfter, 6_000_000, "leftovers are removed the next time")
            try s.assertRestores()
            XCTAssertEqual(try s.open().verify().problems, [])
        }
    }

    func testCleanupKeepsDamagedFiles() throws {
        let s = try Sandbox()
        s.config.keepVersions = 1
        try s.write("steady", random(300_000))
        _ = try s.create()
        for _ in 0..<4 { try s.write("busy", random(1_000_000)); try s.backup() }
        let repo = try s.open()
        let v = try repo.catalog.versions(where: "node=?", [.int(repo.find(s.source + "/steady").node)])[0]
        try s.damage(s.destination + "/data-0001", at: repo.catalog.object(v.chunks[0]).location.offset + 5000)
        let r = try s.open().cleanup(minimumWaste: 0, now: Date() + 31 * 86400)
        XCTAssertEqual(r.problems.count, 1)
        XCTAssertTrue(try s.dataFiles().contains("data-0001"))
        XCTAssertEqual(try s.restore("busy").1.failures, [])
    }

    func testLocks() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        let first = try s.create()
        try first.beginWriting { _ in }
        XCTAssertThrowsError(try s.backup(), "in use on this Mac")
        // A crash leaves the file on the share behind; this Mac may take over.
        let leftover = try Data(contentsOf: URL(fileURLWithPath: s.destination + "/lock"))
        first.endWriting()
        try leftover.write(to: URL(fileURLWithPath: s.destination + "/lock"))
        try s.backup()
        XCTAssertFalse(Disk.exists(s.destination + "/lock"))
        // Another Mac's lock is respected.
        let text = String(decoding: leftover, as: UTF8.self).replacingOccurrences(of: try s.home.machineID(), with: "another")
        try Data(text.utf8).write(to: URL(fileURLWithPath: s.destination + "/lock"))
        XCTAssertThrowsError(try s.backup())
        XCTAssertTrue(Disk.exists(s.destination + "/lock"))
        try s.open().forceUnlock()
        try s.backup()
    }

    func testDeletingABackup() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        _ = try s.create()
        try s.backup()
        // Forgetting leaves the backup itself alone, and the key, so no password is needed.
        try s.open().forget()
        XCTAssertEqual(s.home.names(), [])
        _ = try Repository.connect(to: s.destination, home: s.home)
        try s.assertRestores()

        // Someone else's file in the folder is never deleted.
        try Data("mine".utf8).write(to: URL(fileURLWithPath: s.destination + "/holiday.jpg"))
        try Data("mine".utf8).write(to: URL(fileURLWithPath: s.destination + "/data-notes.txt"))
        XCTAssertEqual(try s.open().deleteEverything(), ["data-notes.txt", "holiday.jpg"])
        XCTAssertEqual(try Disk.list(s.destination), ["data-notes.txt", "holiday.jpg"])
        XCTAssertEqual(s.home.names(), [])
        XCTAssertEqual(try Disk.list(s.home.path + "/keys"), [])
        try FileManager.default.removeItem(atPath: s.destination)

        _ = try s.create()
        try s.backup()
        XCTAssertEqual(try s.open().deleteEverything(), [])
        XCTAssertEqual(try Disk.list(s.share), [])
        XCTAssertTrue(Disk.exists(s.source + "/a"), "the original files are untouched")

        // Not possible while the share is away: that would leave the data without a way to find it.
        _ = try s.create()
        XCTAssertEqual(rename(s.destination, s.share + "/away"), 0)
        XCTAssertThrowsError(try s.open().deleteEverything())
        XCTAssertEqual(s.home.names(), ["Test"])
        XCTAssertTrue(Disk.exists(s.share + "/away/repository.json"))
    }

    func testFailedCreationLeavesNothingBehind() throws {
        let s = try Sandbox()
        s.password = nil
        try Data().write(to: URL(fileURLWithPath: s.home.path))  // a file where the settings folder should go
        XCTAssertThrowsError(try s.create())
        XCTAssertEqual(try Disk.list(s.share), [])
        unlink(s.home.path)
        _ = try s.create()
    }

    func testShareMissingOrReplaced() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        _ = try s.create()
        try s.backup()
        let old = s.share + "/old"
        try Sandbox.shell("/bin/cp", "-R", s.destination, old)
        try s.write("a", "b")
        try s.backup()
        XCTAssertEqual(rename(s.destination, s.share + "/newer"), 0)
        XCTAssertThrowsError(try s.backup(), "not connected")
        XCTAssertFalse(Disk.exists(s.destination))
        // The share was put back to an earlier state: stop, rather than build on something wrong.
        XCTAssertEqual(rename(old, s.destination), 0)
        XCTAssertThrowsError(try s.backup())
        try s.open().rebuild()
        XCTAssertEqual(try s.backup().changedFiles, 1)
        try s.assertRestores()
    }

    /// Two Macs taking turns, or an old copy of this Mac's catalog.
    func testCatalogBehindTheShare() throws {
        let s = try Sandbox()
        try s.write("a", "1")
        _ = try s.create()
        try s.backup()
        try Sandbox.shell("/bin/cp", "-R", s.home.path, s.root + "/oldhome")
        for i in 2..<5 { try s.write("a", "\(i)"); try s.write("n\(i)", random(20_000)); try s.backup() }
        // Unfinished work at the end must not hide the finished backups before it.
        let repo = try s.open()
        try s.write("n9", random(20_000_000))
        repo.failAfterBytes = 10_000_000
        XCTAssertThrowsError(try Backup.run(repo))
        let expected = try history(s)
        try forgetMac(s)
        rename(s.root + "/oldhome", s.home.path)
        try s.delete("n9")
        try s.backup()
        XCTAssertEqual(try history(s).filter { !$0.contains("folder") }, expected.filter { !$0.contains("folder") })
        try s.assertRestores()
    }

    /// The first backup stopped before anything was finished, and then the Mac is replaced. That
    /// isn't an empty backup: it could also be a damaged one, so what is there must stay.
    func testNothingFinishedYet() throws {
        let s = try Sandbox()
        try s.write("a", random(2_000_000))
        let repo = try s.create()
        repo.failAfterBytes = 1_000_000
        XCTAssertThrowsError(try Backup.run(repo))
        repo.endWriting()
        let files = try s.dataFiles()
        XCTAssertEqual(files.count, 1)
        try forgetMac(s)
        unlink(s.destination + "/lock")
        XCTAssertThrowsError(try s.connect()) { XCTAssertTrue("\($0)".contains("No finished backup"), "\($0)") }
        XCTAssertEqual(try s.dataFiles(), files)
        XCTAssertFalse(Disk.exists(s.home.configPath("Test")))
    }

    /// Random changes, failures, cleanups and new Macs. Every version must always hold
    /// exactly what the file held when it was backed up.
    func testRandomHistory() throws {
        rounds(6) { round in
            let s = try Sandbox()
            s.maxFileSize = 2 << 20
            s.config.keepVersions = 3
            _ = try s.create()
            var contents: [Int64: Data] = [:]  // by version id
            for step in 0..<40 {
                for _ in 0..<Int.random(in: 0...6) {
                    let name = ["", "d/", "d/e/"].randomElement()! + "f\(Int.random(in: 0..<8))"
                    switch Int.random(in: 0..<10) {
                    case 0..<6: try? s.write(name, random(Int.random(in: 0...400_000)))
                    case 6: try? s.write(name, "repeated")
                    case 7: try? s.delete(name)
                    case 8: rename(s.source + "/" + name, s.source + "/f\(Int.random(in: 0..<8))")
                    default: if Bool.random() { try? s.delete("d") }
                    }
                }
                let label = "round \(round) step \(step)"
                if Int.random(in: 0..<4) == 0 {
                    let repo = try s.open()
                    repo.commitBytes = 300_000
                    if Bool.random() { repo.failBeforeLocalCommit = true } else { repo.failAfterBytes = Int64.random(in: 0...1_000_000) }
                    if Bool.random() { _ = try? Backup.run(repo) } else { _ = try? repo.cleanup(minimumWaste: 0, now: Date() + 31 * 86400) }
                    repo.endWriting()
                }
                // Not before there is something to load, see testNothingFinishedYet.
                if Int.random(in: 0..<6) == 0, try s.open().catalog.head().sequence > 0 {
                    try self.forgetMac(s)
                    unlink(s.destination + "/lock")
                    if Bool.random() { unlink(s.destination + "/catalog") }
                    _ = try s.connect()
                }
                XCTAssertEqual(try s.backup().warnings, [], label)
                let repo = try s.open()
                try repo.openShare()
                for v in try repo.catalog.versions(where: "kind=1", []) {
                    if v.endedRun == nil {
                        contents[v.id] = try Data(contentsOf: URL(fileURLWithPath: repo.path(of: v.node)))
                    }
                    var stored = Data()
                    for c in v.chunks { stored += try repo.reader.record(at: repo.catalog.object(c).location, expecting: .object).content }
                    if let expected = contents[v.id] { XCTAssertEqual(stored, expected, "\(label) version \(v.id)") }
                }
                if step % 5 == 4, let gone = ["", "/d", "/d/e"].flatMap({ f in ((try? s.open().list(s.source + f)) ?? []).filter(\.isDeleted).map { s.source + f + "/" + $0.name } }).randomElement() {
                    let purged = try s.open().cleanup(purging: gone, minimumWaste: Bool.random() ? 0 : 1 << 20)
                    XCTAssertEqual(purged.problems, [], label)
                    XCTAssertThrowsError(try s.open().find(gone), label)
                    // The numbers of deleted versions can be used again.
                    let left = Set(try s.open().catalog.db.query("SELECT id FROM versions") { $0.int(0) })
                    contents = contents.filter { left.contains($0.key) }
                    try s.assertRestores(label)
                }
                if step % 8 == 7 {
                    try s.assertRestores(label)
                    let r = try s.open().cleanup(minimumWaste: 0, now: Date() + 31 * 86400)
                    XCTAssertEqual(r.problems, [], label)
                    XCTAssertEqual(try s.open().verify().problems, [], label)
                }
            }
        }
    }
}
