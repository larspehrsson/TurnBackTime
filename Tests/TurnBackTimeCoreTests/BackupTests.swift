import XCTest
@testable import TurnBackTimeCore

final class BackupTests: XCTestCase {
    func testEverythingAboutFilesSurvives() throws {
        let s = try Sandbox()
        try s.write("empty", "")
        try s.write("small.txt", "hello")
        try s.write("æøå/日本語 – file.txt", "unicode")
        try s.write("random.bin", random(9_000_001))
        try s.write("text.log", String(repeating: "the same line\n", count: 700_000))
        try s.write("exact-chunk", random(Backup.chunkSize))
        try FileManager.default.createDirectory(atPath: s.source + "/empty folder", withIntermediateDirectories: true)
        symlink("small.txt", s.source + "/link")
        symlink("/does/not/exist", s.source + "/broken link")
        try s.write("tagged", "x")
        ExtendedMetadata(attributes: ["com.apple.metadata:_kMDItemUserTags": random(200), "com.apple.ResourceFork": random(300_000), "user.empty": Data()]).apply(to: s.source + "/tagged").forEach { XCTFail($0) }
        try s.write("acl", "x")
        try Sandbox.shell("/bin/chmod", "+a", "everyone deny delete", s.source + "/acl")
        try s.write("script.sh", "#!/bin/sh")
        chmod(s.source + "/script.sh", 0o755)
        try s.write("locked", "x")
        try s.write("readonly/inside", "x")
        XCTAssertTrue(FileTimes.set(s.source + "/small.txt", modified: 1_000_000_123_456_789, born: 900_000_000_000_000_000 / 1000))
        try Sandbox.shell("/usr/bin/chflags", "hidden", s.source + "/empty")
        try Sandbox.shell("/usr/bin/chflags", "uchg", s.source + "/locked")
        chmod(s.source + "/readonly", 0o555)
        _ = try s.create()
        let r = try s.backup()
        XCTAssertEqual(r.warnings, [])
        XCTAssertEqual(r.newFiles, 13)
        try s.assertRestores()
        let again = try s.backup()
        XCTAssertEqual([again.newFiles, again.changedFiles, again.removedFiles, again.unchangedFiles], [0, 0, 0, 13])
        XCTAssertTrue(try s.open().verify().problems.isEmpty)
    }

    func testSparseFileStaysSmall() throws {
        let s = try Sandbox()
        try s.write("disk.img", random(100))
        XCTAssertEqual(truncate(s.source + "/disk.img", 200 << 20), 0)
        _ = try s.create()
        XCTAssertLessThan(try s.backup().bytesStored, 1 << 20)
        let (path, _) = try s.restore("disk.img")
        XCTAssertEqual(try Disk.status(path).st_size, 200 << 20)
        XCTAssertLessThan(try Disk.status(path).st_blocks * 512, 20 << 20)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), try Data(contentsOf: URL(fileURLWithPath: s.source + "/disk.img")))
    }

    func testVersions() throws {
        let s = try Sandbox()
        _ = try s.create()
        for text in ["one", "two", "three"] { try s.write("a.txt", text); try s.write("other", "same"); try s.backup(); usleep(20_000) }
        let v = try s.open().versions(of: s.source + "/a.txt")
        XCTAssertEqual(v.map(\.isCurrent), [true, false, false])
        for (version, text) in zip(v, ["three", "two", "one"]) {
            let (path, _) = try s.restore("a.txt", .version(version.id))
            XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), text)
            let (folder, _) = try s.restore("", .at(version.backedUp.addingTimeInterval(0.005)))
            XCTAssertEqual(try String(contentsOfFile: folder + "/a.txt", encoding: .utf8), text)
        }
        XCTAssertEqual(try s.open().versions(of: s.source + "/other").count, 1, "rewriting the same contents isn't a new version")
        // Different permissions aren't a new version either, but they are remembered.
        chmod(s.source + "/a.txt", 0o600)
        try s.backup()
        XCTAssertEqual(try s.open().versions(of: s.source + "/a.txt").count, 3)
        try s.assertRestores()
        XCTAssertThrowsError(try s.restore("a.txt", .version(9999)))
        XCTAssertThrowsError(try s.restore("", .at(Date(timeIntervalSince1970: 0))))
    }

    /// The times that are shown leave out the rest of the second.
    func testTimesAsTheyAreShown() throws {
        let s = try Sandbox()
        _ = try s.create()
        for text in ["one", "two", "three"] {
            try s.write("a.txt", text)
            try s.backup()
            Thread.sleep(forTimeInterval: 1.1)
        }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let v = try s.open().versions(of: s.source + "/a.txt")
        for (version, text) in zip(v, ["three", "two", "one"]) {
            let time = try XCTUnwrap(Restore.time(f.string(from: version.backedUp)))
            let (path, r) = try s.restore("a.txt", .at(time))
            XCTAssertEqual(try? String(contentsOfFile: path, encoding: .utf8), text)
            XCTAssertEqual(r.backup, version.backedUp)
        }
        XCTAssertNil(try s.restore("a.txt").1.backup)
        // Without seconds it is the whole minute, and without a time the whole day.
        func end(_ text: String) -> String { Restore.time(text).map { f.string(from: $0) } ?? "nothing" }
        XCTAssertEqual(end("2026-12-23 14:30:05"), "2026-12-23 14:30:06")
        XCTAssertEqual(end("2026-12-23 14:30"), "2026-12-23 14:31:00")
        XCTAssertEqual(end("2026-12-23"), "2026-12-24 00:00:00")
        for text in ["", "yesterday", "2026-12-23 14", "14:30"] { XCTAssertEqual(end(text), "nothing", text) }
    }

    func testDeletedFilesCanBeFoundAndRestored() throws {
        let s = try Sandbox()
        try s.write("dir/keep", "k")
        try s.write("dir/gone", "g")
        try s.write("dir/sub/deep", "d")
        _ = try s.create()
        try s.backup()
        try s.delete("dir/gone")
        XCTAssertEqual(try s.backup().removedFiles, 1)
        XCTAssertEqual(try s.open().list(s.source + "/dir").filter(\.isDeleted).map(\.name), ["gone"])
        XCTAssertEqual(try String(contentsOfFile: s.restore("dir/gone").0, encoding: .utf8), "g")
        try s.assertRestores()
        try s.delete("dir")
        XCTAssertEqual(try s.backup().removedFiles, 2)
        XCTAssertEqual(try Sandbox.snapshot(s.restore("dir").0, dates: false).keys.sorted(), ["", "/keep", "/sub", "/sub/deep"])
        // A file where a folder was, and back.
        try s.write("dir", "now a file")
        try s.backup()
        try s.assertRestores()
        try s.delete("dir")
        try s.write("dir/keep", "again")
        try s.backup()
        try s.assertRestores()
    }

    func testUnreadableIsNotDeleted() throws {
        let s = try Sandbox()
        try s.write("dir/a", "a")
        try s.write("secret", "s")
        _ = try s.create()
        try s.backup()
        chmod(s.source + "/dir", 0)
        chmod(s.source + "/secret", 0)
        let r = try s.backup()
        XCTAssertEqual(r.removedFiles, 0)
        XCTAssertGreaterThanOrEqual(r.warnings.count, 2)
        XCTAssertEqual(try String(contentsOfFile: s.restore("dir/a").0, encoding: .utf8), "a")
        chmod(s.source + "/dir", 0o755)
        chmod(s.source + "/secret", 0o644)
        // The whole source gone, as when an external drive is unplugged.
        rename(s.source, s.root + "/elsewhere")
        let missing = try s.backup()
        XCTAssertEqual(missing.removedFiles, 0)
        XCTAssertEqual(missing.warnings.count, 1)
        rename(s.root + "/elsewhere", s.source)
        try s.backup()
        try s.assertRestores()
    }

    func testRemovedSourceIsKeptAsDeleted() throws {
        let s = try Sandbox()
        try s.write("one/a", "a")
        try s.write("two/b", "b")
        s.config.sources = [s.source + "/one", s.source + "/two"]
        _ = try s.create()
        XCTAssertEqual(try s.backup().newFiles, 2)
        s.config.sources = [s.source + "/two"]
        XCTAssertEqual(try s.backup().removedFiles, 1)
        XCTAssertEqual(try String(contentsOfFile: s.restore("one/a").0, encoding: .utf8), "a")
        // Going from a folder to one inside it, and back.
        s.config.sources = [s.source]
        try s.backup()
        try s.assertRestores()
        s.config.sources = [s.source + "/two"]
        try s.backup()
        s.config.sources = [s.source]
        try s.backup()
        try s.assertRestores()
    }

    func testDuplicatesAreStoredOnce() throws {
        let s = try Sandbox()
        let big = random(20_000_000)
        try s.write("a", big)
        try s.write("b", big)
        _ = try s.create()
        let first = try s.backup()
        XCTAssertLessThan(first.bytesStored, 21_000_000)
        rename(s.source + "/a", s.source + "/moved")
        XCTAssertLessThan(try s.backup().bytesStored, 100_000)
        var changed = big
        changed[10_000_000] ^= 1
        try s.write("b", changed)
        XCTAssertLessThan(try s.backup().bytesStored, 5_000_000, "only the changed piece")
        try s.assertRestores()
    }

    func testBackupDoesNotContainItself() throws {
        let s = try Sandbox()
        s.config.sources = [s.root]
        try s.write("a", "a")
        _ = try s.create()
        XCTAssertEqual(try s.backup().newFiles, s.isOnRealShare ? 2 : 1)  // the link to the drive counts
        XCTAssertEqual(try s.backup().newFiles, 0)
    }

    func testRestoreDoesNotOverwriteUnlessAsked() throws {
        let s = try Sandbox()
        try s.write("a", "old")
        try s.write("b", "b")
        _ = try s.create()
        try s.backup()
        try s.write("a", "precious")
        try s.delete("b")
        let careful = try Restore.run(s.open(), path: s.source)
        XCTAssertEqual(careful.skipped, [s.source + "/a"])
        XCTAssertEqual(careful.restored, 1)
        XCTAssertEqual(try String(contentsOfFile: s.source + "/a", encoding: .utf8), "precious")
        XCTAssertEqual(try Restore.run(s.open(), path: s.source, overwrite: true).restored, 2)
        XCTAssertEqual(try String(contentsOfFile: s.source + "/a", encoding: .utf8), "old")
        XCTAssertEqual(try Disk.list(s.source), ["a", "b"], "no temporary files left")
    }

    /// Every restore gets one line, with what it did. It is never taken for a backup.
    func testRestoresInTheLog() throws {
        let s = try Sandbox()
        try s.write("a", "old")
        try s.write("d/b", "bbb")
        _ = try s.create()
        try s.backup()
        try s.write("a", "newer")
        try s.backup()
        let backups = s.home.activities("Test"), stamp = s.home.activityStamp("Test"), nothing = s.home.restoreStamp("Test")
        let first = try XCTUnwrap(try s.open().completeRuns().last), a = s.source + "/a", d = s.source + "/d"
        func last() throws -> Activity { try XCTUnwrap(s.home.restores("Test").last) }

        // Several things to another folder.
        let there = s.root + "/there"
        XCTAssertEqual(try Restore.run(s.open(), [.init(path: a, selection: .run(first.id)), .init(path: d, selection: .run(first.id))], to: there).restored, 2)
        XCTAssertNotEqual(s.home.restoreStamp("Test"), nothing, "or the app wouldn't show it")
        var expected = Activity.Restored(paths: [a, d])
        (expected.folder, expected.files, expected.bytes) = (there, 2, 6)
        expected.backup = first.finished
        XCTAssertEqual(try last().restored, expected)
        XCTAssertNil(try last().error)
        XCTAssertGreaterThanOrEqual(try last().finished, try last().started)

        // Where it was, over a file that is there or not.
        try s.delete("d")
        for overwrite in [false, true] {
            _ = try Restore.run(s.open(), [.init(path: s.source, selection: .latest)], overwrite: overwrite)
            expected = .init(paths: [s.source])
            (expected.overwrite, expected.files, expected.bytes, expected.skipped) = overwrite ? (true, 2, 8, 0) : (false, 1, 3, 1)
            XCTAssertEqual(try last().restored, expected)
        }
        // A version says which backup it is from.
        let version = try XCTUnwrap(try s.open().versions(of: a).last)
        XCTAssertEqual(try Restore.run(s.open(), [.init(path: a, selection: .version(version.id))], overwrite: true).backup, version.backedUp)
        XCTAssertEqual(try last().restored?.backup, version.backedUp)

        // One that can't be put back, and one that fails halfway.
        try s.delete("d")
        try s.write("d", "in the way")
        _ = try Restore.run(s.open(), [.init(path: s.source, selection: .latest)])
        XCTAssertEqual(try last().restored?.failed, 1)
        XCTAssertEqual(try last().warnings.count, 1)
        XCTAssertThrowsError(try Restore.run(s.open(), [.init(path: a, selection: .latest), .init(path: s.source + "/never", selection: .latest)], to: s.root + "/half"))
        XCTAssertEqual(try last().restored?.files, 1)
        XCTAssertNotNil(try last().error)

        // Many have only the first ones by name.
        _ = try Restore.run(s.open(), (0..<80).map { _ in .init(path: a, selection: .latest) }, to: s.root + "/many")
        XCTAssertEqual(try last().restored?.items, 80)
        XCTAssertEqual(try last().restored?.paths.count, Activity.mostPaths)
        XCTAssertEqual(try last().restored?.skipped, 79)

        // Neither a copy to look at, nor a try without the password.
        let count = s.home.restores("Test").count
        XCTAssertEqual(count, 7)
        _ = try Restore.run(s.open(), [.init(path: a, selection: .latest)], to: s.root + "/copy", isLogged: false)
        try FileManager.default.removeItem(atPath: s.home.path + "/keys")
        XCTAssertThrowsError(try Restore.run(s.open(), [.init(path: a, selection: .latest)], to: s.root + "/locked")) { XCTAssertTrue($0 is PasswordNeeded, "\($0)") }
        XCTAssertEqual(s.home.restores("Test").count, count)

        XCTAssertEqual(s.home.activityStamp("Test"), stamp)
        XCTAssertEqual(try s.open().activity().count, backups.count)
        XCTAssertEqual(try s.open().log().count, backups.count + count)
        XCTAssertNotNil(try s.open().log().first?.restored)
    }

    func testRestoreDoesNotFollowLinks() throws {
        let s = try Sandbox()
        try s.write("dir/a", "a")
        _ = try s.create()
        try s.backup()
        try s.delete("dir")
        try FileManager.default.createDirectory(atPath: s.root + "/outside", withIntermediateDirectories: true)
        symlink(s.root + "/outside", s.source + "/dir")
        let r = try Restore.run(s.open(), path: s.source, overwrite: true)
        XCTAssertEqual(r.failures.count, 1)
        XCTAssertEqual(try Disk.list(s.root + "/outside"), [])
    }

    func testDryRunChangesNothing() throws {
        let s = try Sandbox()
        try s.write("dir/a", "a")
        _ = try s.create()
        XCTAssertEqual(try Backup.run(s.open(), dryRun: true).newFiles, 1)
        XCTAssertEqual(try s.dataFiles(), [])
        try s.backup()
        try s.write("dir/a", "changed")
        try s.write("dir/new/b", "b")
        let r = try Backup.run(s.open(), dryRun: true)
        XCTAssertEqual([r.newFiles, r.changedFiles], [1, 1])
        XCTAssertEqual(try s.open().versions(of: s.source + "/dir/a").count, 1)
    }

    func testRegenerableFoldersNeedTheirProjectFile() throws {
        let s = try Sandbox()
        for d in ["js", "plain"] { try s.write("\(d)/node_modules/x/index.js", "x"); try s.write("\(d)/build/out", "x") }
        try s.write("js/package.json", "{}")
        try s.write("rust/Cargo.toml", "")
        try s.write("rust/target/debug/x.o", "x")
        try s.write("art/target/drawing", "x")
        try s.write("cache/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n")
        try s.write("py/.venv/pyvenv.cfg", "")
        try s.write("py/env/pyvenv.cfg", "")
        try s.write("deploy/env/production", "x")
        _ = try s.create()
        let r = try s.backup()
        XCTAssertEqual(r.skippedFolders.map { String($0.dropFirst(s.source.count + 1)) }.sorted(),
                       ["cache", "js/node_modules", "py/.venv", "py/env", "rust/target"])
        XCTAssertEqual(try s.open().list(s.source + "/plain").map(\.name), ["build", "node_modules"])
        XCTAssertEqual(try s.open().list(s.source + "/art").map(\.name), ["target"])
        XCTAssertEqual(try s.open().list(s.source + "/deploy").map(\.name), ["env"])
        s.config.skipRegenerable = false
        try s.backup()
        try s.assertRestores()
    }
}
