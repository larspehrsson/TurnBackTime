import XCTest
@testable import TurnBackTimeCore

final class BrowseTests: XCTestCase {
    func testChangesOfABackup() throws {
        let s = try Sandbox()
        _ = try s.create()
        func changes(_ n: Int, limit: Int = 5000) throws -> ChangeList { let r = try s.open(); return try r.changes(in: r.catalog.runs()[n], limit: limit) }
        func text(_ list: ChangeList) -> [String] { list.changes.map { "\($0.kind) \($0.path.dropFirst(s.source.count + 1)) \($0.size ?? -1)" } }
        for name in ["a", "b", "folder/c", "folder/d"] { try s.write(name, name) }
        var seen: [Change] = [], at: Set<String> = []
        func backup() throws { _ = try Backup.run(s.open(), progress: { r in seen = r.recent; if let c = r.current { at.insert(c) } }) }
        try backup()
        XCTAssertEqual(text(try changes(0)), ["new a 1", "new b 1", "new folder/c 8", "new folder/d 8"])
        XCTAssertEqual(Set(seen.map(\.path)), Set(["a", "b", "folder/c", "folder/d"].map { s.source + "/" + $0 }))
        XCTAssertTrue(at.contains { $0.hasPrefix(s.source) })

        usleep(20_000)
        try s.write("a", "longer")
        try s.write("e", "new")
        try FileManager.default.removeItem(atPath: s.source + "/folder")
        try backup()
        XCTAssertEqual(text(try changes(1)), ["changed a 6", "new e 3", "deleted folder/c 8", "deleted folder/d 8"])
        XCTAssertEqual(try changes(1).counts, [.changed: 1, .new: 1, .deleted: 2])
        XCTAssertEqual(text(try changes(0)).count, 4, "still what the first one did")
        XCTAssertEqual(text(try changes(0, limit: 2)), ["new folder/c 8", "new folder/d 8"], "the largest ones")
        XCTAssertEqual(try changes(0, limit: 2).counts, [.new: 4])
        try backup()
        XCTAssertEqual(try changes(2).changes, [])
        XCTAssertEqual(try s.open().changes(in: RunInfo(id: 1, started: .distantPast, finished: Date(), complete: true)).changes, [], "not in the catalog")
    }

    func testRenamedFiles() throws {
        let s = try Sandbox()
        s.maxFileSize = 8 << 20
        _ = try s.create()
        func rename(_ a: String, _ b: String) throws { try FileManager.default.moveItem(atPath: s.source + "/" + a, toPath: s.source + "/" + b) }
        func lines(_ repo: Repository, _ run: RunInfo) throws -> [String] {
            func short(_ path: String) -> String { String(path.dropFirst(s.source.count + 1)) }
            return try repo.changes(in: run).changes.map { "\($0.kind) \(short($0.path))" + ($0.from.map { " < " + short($0) } ?? "") }
        }
        func last() throws -> Activity { try XCTUnwrap(s.open().activity().first) }
        func counts(_ a: Activity) -> [Int64] { Change.Kind.allCases.map(a.count) }

        let large = random(9_000_000)
        for (name, data) in [("a", Data("a".utf8)), ("large", large), ("empty", Data()), ("edited", Data("1".utf8)), ("copied", Data("copied".utf8)), ("again", Data("again".utf8)), ("Case", Data("case".utf8))] { try s.write(name, data) }
        // Identical ones, as from an archive: contents and dates don't tell them apart.
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        for name in ["pack/x/init", "pack/y/init", "pack/z/other"] {
            try s.write(name, "")
            XCTAssertTrue(FileTimes.set(s.source + "/" + name, modified: 1_600_000_000_000_000_000, born: 1_600_000_000_000_000_000), "\(date)")
        }
        symlink("a", s.source + "/link")
        let first = try s.backup()
        XCTAssertEqual([first.newFiles, first.renamedFiles], [11, 0])
        XCTAssertNil(try last().renamedFiles)

        try rename("a", "b")
        try FileManager.default.createDirectory(atPath: s.source + "/folder", withIntermediateDirectories: true)
        try rename("large", "folder/large")
        try rename("empty", "nothing")
        try rename("link", "folder/link2")
        try rename("pack", "moved")
        try rename("Case", "case")
        try rename("edited", "edited2")
        try s.write("edited2", "12")
        _ = try Sandbox.shell("/bin/cp", "-p", s.source + "/copied", s.source + "/copy")  // the original stays
        try s.delete("again")
        usleep(20_000)
        try s.write("again2", "again")  // the same contents, but made separately
        let r = try s.backup()
        XCTAssertEqual([r.newFiles, r.changedFiles, r.renamedFiles, r.removedFiles, r.unchangedFiles], [3, 0, 8, 2, 1])
        XCTAssertEqual(r.filesSeen, 12)
        let expected = [
            "renamed b < a", "renamed case < Case", "new copy", "new edited2", "renamed folder/large < large", "renamed folder/link2 < link", "deleted again", "new again2",
            "renamed moved/x/init < pack/x/init", "renamed moved/y/init < pack/y/init", "renamed moved/z/other < pack/z/other", "renamed nothing < empty", "deleted edited",
        ]
        let a = try last()
        XCTAssertEqual(Set(try lines(s.open(), a.run!)), Set(expected))
        XCTAssertEqual(counts(a), [3, 0, 8, 2])
        XCTAssertEqual([a.run!.newFiles, a.run!.removedFiles], [11, 10], "in the backup it stays as it was, for older versions")
        // As an older version wrote it.
        var old = a
        old.renamedFiles = nil
        XCTAssertEqual(counts(old), [11, 0, 0, 10])

        // Both names can be restored, each with what it had.
        XCTAssertEqual(try s.open().versions(of: s.source + "/large").count, 1)
        XCTAssertEqual(try s.restore("large").1.restored, 1)
        try s.assertRestores()

        // Without the drive too, and after it is copied to the drive.
        Darwin.rename(s.share, s.share + "-away")
        try rename("b", "c")
        let offline = try s.backup()
        XCTAssertTrue(offline.offline)
        XCTAssertEqual([offline.newFiles, offline.renamedFiles, offline.removedFiles], [0, 1, 0])
        XCTAssertEqual(try lines(s.open(), last().run!), ["renamed c < b"])
        let run = try last().run!
        Darwin.rename(s.share + "-away", s.share)
        try s.backup()
        XCTAssertEqual(try lines(s.open(), run), ["renamed c < b"])
        try s.assertRestores()
    }

    func testLatestChangesAreLimited() throws {
        var r = BackupReport()
        for i in 0..<1000 { r.found("/\(i)", .new) }
        XCTAssertLessThanOrEqual(r.recent.count, 400)
        XCTAssertGreaterThanOrEqual(r.recent.count, 200)
        XCTAssertEqual(r.recent.last?.path, "/999")
        XCTAssertEqual(Set(r.recent.map(\.id)).count, r.recent.count)
        var running = Running(process: 1, started: Date(), filesSeen: 7)
        (running.current, running.recent) = ("/here", r.recent)
        let shown = BackupReport(try JSON.decoder().decode(Running.self, from: JSON.encoder().encode(running)))
        XCTAssertEqual(shown.recent, r.recent)
        XCTAssertEqual([shown.current, "\(shown.filesSeen)"], ["/here", "7"])
        // From a version that didn't say.
        (running.current, running.recent) = (nil, nil)
        XCTAssertEqual(BackupReport(try JSON.decoder().decode(Running.self, from: JSON.encoder().encode(running))).recent, [])
    }

    func testTreeAtDifferentMoments() throws {
        let s = try Sandbox()
        try s.write("dir/a_1.txt", "one")
        try s.write("dir/b", "b")
        _ = try s.create()
        try s.backup()
        try s.write("dir/a_1.txt", "second")
        try s.delete("dir/b")
        try s.write("dir/c%", "c")
        try s.backup()
        let repo = try s.open()
        func names(_ m: Moment) throws -> [String] {
            var node: Int64 = 0
            for part in (s.source + "/dir").split(separator: "/") {
                node = try XCTUnwrap(repo.children(of: node, at: m).first { $0.name == part }).node
            }
            return try repo.children(of: node, at: m).sorted { $0.name < $1.name }.map { "\($0.name) \($0.size) \($0.versions)\($0.isDeleted ? " deleted" : "")" }
        }
        XCTAssertEqual(try names(.everything), ["a_1.txt 6 2", "b 1 1 deleted", "c% 1 1"])
        XCTAssertEqual(try names(.run(1)), ["a_1.txt 3 2", "b 1 1"])
        XCTAssertEqual(try names(.run(2)), ["a_1.txt 6 2", "c% 1 1"])
        // The second backup found that it was gone. In the first one it wasn't.
        func deleted(_ m: Moment) throws -> Date? { try XCTUnwrap(repo.search("b", at: m).first { $0.path == s.source + "/dir/b" }).item.deleted }
        XCTAssertEqual(try deleted(.everything), try repo.completeRuns().first?.finished)
        XCTAssertNil(try deleted(.run(1)))
        XCTAssertNil(try XCTUnwrap(repo.search("A_", at: .everything).first).item.deleted)
        XCTAssertEqual(try repo.search("A_", at: .everything).map(\.path), [s.source + "/dir/a_1.txt"])
        XCTAssertEqual(try repo.search("%", at: .everything).map(\.item.name), ["c%"])
        XCTAssertEqual(try repo.search("b", at: .run(2)).filter { !$0.item.isFolder }.count, 0)
        XCTAssertEqual(try Disk.list(s.restore("dir", .run(1)).0), ["a_1.txt", "b"])
        XCTAssertThrowsError(try s.restore("dir/c%", .run(1)))
    }

    /// The size of a folder is what recovering it brings back.
    func testFolderSizes() throws {
        let s = try Sandbox()
        try s.write("dir/a", "123")
        try s.write("dir/sub/b", "12345")
        try s.write("dir/sub/deep/c", "1234567")
        try s.write("dir/sub/old", "12345678901")
        try s.write("dir/empty/x", "")
        try s.write("other", "1")
        _ = try s.create()
        try s.backup()
        try s.delete("dir/sub/old")
        try s.backup()
        try s.write("dir/a", "longer than before")
        try s.backup()
        try s.delete("dir/sub")
        try s.backup()
        let repo = try s.open()
        func check(_ path: String, _ moment: Moment, _ expected: Int64?, line: UInt = #line) throws {
            let full = path.isEmpty ? s.source : s.source + "/" + path
            XCTAssertEqual(try repo.folderSizes(at: moment)[try repo.find(full).node], expected, line: line)
            guard let expected else { return }
            var selection = Restore.Selection.latest
            if case .run(let id) = moment { selection = .run(id) }
            let to = s.root + "/restored-\(UUID())"
            XCTAssertEqual(try Restore.run(s.open(), path: full, selection: selection, to: to).bytes, expected, "restored", line: line)
        }
        try check("dir", .run(1), 26)
        try check("dir/sub", .run(1), 23)
        try check("", .run(1), 27)
        try check("dir/sub", .run(2), 12)
        try check("dir", .run(3), 30)
        try check("dir/sub/deep", .run(3), 7)
        try check("dir/sub", .run(4), nil)
        // Deleted files don't count, unless the folder was deleted too. Then it is what it had at the end.
        try check("dir", .everything, 18)
        try check("", .everything, 19)
        try check("dir/sub", .everything, 12)
        try check("dir/sub/deep", .everything, 7)
        try check("dir/empty", .everything, nil)
        // All the way up, where nothing itself is backed up.
        let top = try repo.children(of: nil, at: .everything)
        XCTAssertEqual(top.map { try? repo.folderSizes(at: .everything)[$0.node] }, [19])
        // What is there now, for the page that shows what is backed up.
        XCTAssertEqual(repo.present(at: s.source + "/dir")?.node, try repo.find(s.source + "/dir").node)
        XCTAssertEqual(repo.present(at: s.source + "/other")?.size, 1)
        XCTAssertEqual(repo.present(at: s.source + "/other")?.isFolder, false)
        XCTAssertEqual(repo.present(at: (s.source as NSString).deletingLastPathComponent)?.isFolder, true, "a source is in it")
        XCTAssertNil(repo.present(at: s.source + "/dir/sub"))
        XCTAssertNil(repo.present(at: s.source + "/never"))
        // It is back.
        try s.write("dir/sub/new", "1234")
        try s.backup()
        try check("dir/sub", .everything, 4)
        try check("dir/sub/deep", .everything, 7)
        try check("", .everything, 23)
    }

    func testActivityAndStopping() throws {
        let s = try Sandbox()
        for i in 0..<40 { try s.write("d\(i)/f", random(3_000_000)) }
        _ = try s.create()
        var stop = false
        XCTAssertThrowsError(try Backup.run(s.open(), cancelled: { stop }, progress: { if $0.filesSeen > 10 { stop = true } })) { XCTAssertTrue($0 is Cancelled) }
        let done = try s.open().summary().files
        XCTAssertGreaterThan(done, 10)
        XCTAssertLessThan(done, 40)
        XCTAssertEqual(try s.backup().unchangedFiles, Int(done), "continues from there")
        try s.assertRestores()
        XCTAssertEqual(rename(s.destination, s.share + "/away"), 0)
        XCTAssertThrowsError(try s.backup())
        XCTAssertEqual(rename(s.share + "/away", s.destination), 0)
        let log = try s.open().activity()
        XCTAssertEqual(log.map(\.cancelled), [false, false, true])
        XCTAssertEqual(log.map { $0.error == nil }, [false, true, false])
        XCTAssertEqual(log[1].run?.totalFiles, 40)
        XCTAssertEqual(log[1].run?.totalBytes, 120_000_000)
    }

    func testExcludedPaths() throws {
        let s = try Sandbox()
        try s.write("a/x", "1")
        try s.write("b/x", "2")
        s.config.excludedPaths = [s.source + "/a/x"]
        _ = try s.create()
        XCTAssertEqual(try s.backup().newFiles, 1)
    }

    func testTickingFolders() {
        let contents = ["/h": ["/h/a", "/h/b", "/h/file"], "/h/a": ["/h/a/1", "/h/a/2"], "/h/a/1": ["/h/a/1/x", "/h/a/1/y"]]
        let list = { contents[$0] ?? [] }
        var s = FolderSelection()
        s.toggle("/h/a", contents: list)
        XCTAssertEqual([s.state(of: "/h"), s.state(of: "/h/a"), s.state(of: "/h/a/1"), s.state(of: "/h/b")], [.mixed, .on, .on, .off])
        s.toggle("/h", contents: list)  // from mixed to on
        XCTAssertEqual(s, FolderSelection(included: ["/h"]))
        s.toggle("/h/a", contents: list)
        XCTAssertEqual(s, FolderSelection(included: ["/h"], excluded: ["/h/a"]))
        XCTAssertEqual([s.state(of: "/h"), s.state(of: "/h/a"), s.state(of: "/h/a/1")], [.mixed, .off, .off])
        s.toggle("/h/a/1/x", contents: list)
        XCTAssertEqual(s, FolderSelection(included: ["/h"], excluded: ["/h/a/1/y", "/h/a/2"]))
        XCTAssertEqual([s.state(of: "/h/a"), s.state(of: "/h/a/1/x"), s.state(of: "/h/a/2")], [.mixed, .on, .off])
        s.toggle("/h/a/1/x", contents: list)
        XCTAssertEqual(s.state(of: "/h/a/1/x"), .off)
        s.toggle("/h", contents: list)
        s.toggle("/h", contents: list)
        XCTAssertEqual(s, FolderSelection())
        // Similar names aren't inside each other.
        s.toggle("/h/ab", contents: list)
        XCTAssertEqual(s.state(of: "/h/a"), .off)
    }

    func testCoverage() throws {
        let s = try Sandbox()
        for f in ["a/b.txt", "a/c.log", "js/package.json", "js/node_modules/x/y.js", "out/d"] { try s.write(f, "x") }
        s.config.exclude = ["*.log"]
        s.config.excludedPaths = [s.source + "/out"]
        XCTAssertEqual(s.config.coverage(of: s.source), .included)
        XCTAssertEqual(s.config.coverage(of: s.source + "/a/b.txt"), .included)
        XCTAssertEqual(s.config.coverage(of: s.source + "/js/package.json"), .included)
        XCTAssertEqual(s.config.coverage(of: s.root), .outside)
        XCTAssertEqual(s.config.coverage(of: s.source + "x"), .outside)
        for (path, word) in [("a/c.log", "exclusions"), ("js/node_modules/x/y.js", "recreated"), ("out/d", "unticked")] {
            guard case .leftOut(let why) = s.config.coverage(of: s.source + "/" + path) else { XCTFail(path); continue }
            XCTAssertTrue(why.contains(word), why)
        }

        // The answer has to be the same as what a backup really does.
        _ = try s.create()
        try s.backup()
        let repo = try s.open()
        for f in ["a/b.txt", "a/c.log", "js/package.json", "js/node_modules/x/y.js", "out/d", "a", "out"] {
            XCTAssertEqual(repo.entry(for: s.source + "/" + f) != nil, s.config.coverage(of: s.source + "/" + f) == .included, f)
        }
        XCTAssertEqual(repo.entry(for: s.source + "/a")?.isFolder, true)
        XCTAssertEqual(repo.entry(for: s.source + "/a/b.txt")?.isFolder, false)
        XCTAssertEqual(repo.entry(for: s.root)?.isFolder, true)
    }
}
