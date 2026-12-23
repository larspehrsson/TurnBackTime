import XCTest
@testable import TurnBackTimeCore

final class BrowseTests: XCTestCase {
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
        XCTAssertEqual(try repo.search("A_", at: .everything).map(\.path), [s.source + "/dir/a_1.txt"])
        XCTAssertEqual(try repo.search("%", at: .everything).map(\.item.name), ["c%"])
        XCTAssertEqual(try repo.search("b", at: .run(2)).filter { !$0.item.isFolder }.count, 0)
        XCTAssertEqual(try Disk.list(s.restore("dir", .run(1)).0), ["a_1.txt", "b"])
        XCTAssertThrowsError(try s.restore("dir/c%", .run(1)))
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
        rename(s.destination, s.root + "/away")
        XCTAssertThrowsError(try s.backup())
        rename(s.root + "/away", s.destination)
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
