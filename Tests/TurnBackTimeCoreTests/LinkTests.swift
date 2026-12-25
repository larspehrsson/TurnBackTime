import XCTest
@testable import TurnBackTimeCore

final class LinkTests: XCTestCase {
    private func write(_ path: String, _ text: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    /// What is in the backup now, without the sandbox's own folder in front.
    private func current(_ s: Sandbox) throws -> [String] {
        let repo = try s.open()
        func walk(_ node: Int64, _ path: String) throws -> [String] {
            try repo.children(of: node, at: .everything).filter { !$0.isDeleted }.flatMap { item in
                item.isFolder ? try walk(item.node, path + "/" + item.name) : [path + "/" + item.name]
            }
        }
        return try walk(0, "").map { String($0.dropFirst(s.root.count + 1)) }.sorted()
    }

    func testFollowingLinks() throws {
        let s = try Sandbox(), out = s.root + "/outside"
        try s.write("own/file", "own")
        try write(out + "/dir/a", "a")
        try write(out + "/dir/sub/b", "b")
        try write(out + "/dir/skip.log", "log")
        try write(out + "/single", "single")
        try write(out + "/unrelated", "never")
        try write(out + "/js/package.json", "{}")
        try write(out + "/js/node_modules/x", "x")
        symlink(out + "/dir", s.source + "/to folder")
        symlink("../outside/hop", s.source + "/chain")       // relative, and through a second link
        symlink("single", out + "/hop")
        symlink("own", s.source + "/inside")                 // backed up already
        symlink("..", s.source + "/own/loop")
        symlink("/", s.source + "/everything")
        symlink("/usr/bin/true", s.source + "/system")
        symlink("/does/not/exist", s.source + "/broken")
        symlink(out + "/js/node_modules", s.source + "/recreatable")
        symlink(s.share, out + "/dir/share")                 // leads to the backup itself
        symlink(s.destination, out + "/dir/backup")
        s.config.exclude = ["*.log"]
        let links = ["broken", "chain", "everything", "inside", "own/file", "own/loop", "recreatable", "system", "to folder"].map { "source/" + $0 }

        _ = try s.create()
        try s.backup()
        XCTAssertEqual(try current(s), links)

        s.config.followLinks = true
        let followed = (links + ["outside/dir/a", "outside/dir/backup", "outside/dir/share", "outside/dir/sub/b", "outside/hop", "outside/single"]).sorted()
        XCTAssertEqual(try Backup.run(s.open(), dryRun: true).newFiles, 6)
        let r = try s.backup()
        XCTAssertEqual(r.newFiles, 6)
        XCTAssertEqual(try current(s), followed)
        XCTAssertEqual(r.warnings.count, s.isOnRealShare ? 3 : 2, "\(r.warnings)")  // the loop and "/", and a network drive

        // Nothing changed, so nothing happens.
        for dryRun in [true, false] {
            let again = try Backup.run(s.open(), dryRun: dryRun)
            XCTAssertEqual([again.newFiles, again.changedFiles, again.removedFiles, Int(again.bytesStored)], [0, 0, 0, 0])
        }
        try s.assertRestores()
        XCTAssertEqual(try String(contentsOfFile: s.restoreFrom(out + "/dir") + "/sub/b", encoding: .utf8), "b")

        // A disk that isn't connected, or a source that can't be read, never counts as deleted.
        rename(out, s.root + "/unplugged")
        XCTAssertEqual(try s.backup().removedFiles, 0)
        rename(s.root + "/unplugged", out)
        chmod(s.source, 0)
        XCTAssertEqual(try s.backup().removedFiles, 0)
        chmod(s.source, 0o755)
        XCTAssertEqual(try current(s), followed)

        // Without the link, or without following, it isn't part of the backup any more.
        try s.delete("chain")
        XCTAssertEqual(try s.backup().removedFiles, 3)
        XCTAssertFalse(try current(s).contains("outside/single"))
        s.config.followLinks = false
        try s.backup()
        XCTAssertEqual(try current(s), links.filter { $0 != "source/chain" })
    }

    /// A link can lead to a folder with a source in it, or with something in it that was
    /// followed before, also when what is between them is left out.
    func testOverlappingLinks() throws {
        let s = try Sandbox(), big = s.root + "/big"
        try write(big + "/cache/deep/a", "a")
        try write(big + "/cache/other", "x")
        try write(big + "/b", "b")
        try write(big + "/src/c", "c")
        symlink(big + "/cache/deep", s.source + "/1")
        symlink(big, s.source + "/2")
        s.config.sources.append(big + "/src")
        s.config.exclude = ["cache/"]
        s.config.followLinks = true
        _ = try s.create()
        for round in 1...3 {
            let r = try s.backup()
            XCTAssertEqual([r.newFiles, r.changedFiles, r.removedFiles, r.filesSeen], [round == 1 ? 5 : 0, 0, 0, 5], "round \(round)")
            XCTAssertEqual(try current(s), ["big/b", "big/cache/deep/a", "big/src/c", "source/1", "source/2"])
        }
    }
}

private extension Sandbox {
    func restoreFrom(_ path: String) throws -> String {
        let to = root + "/restored-\(UUID().uuidString)"
        XCTAssertEqual(try Restore.run(open(), path: path, selection: .latest, to: to, overwrite: false).failures, [])
        return to + "/" + (path as NSString).lastPathComponent
    }
}
