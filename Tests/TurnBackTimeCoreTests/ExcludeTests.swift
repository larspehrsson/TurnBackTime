import XCTest
@testable import TurnBackTimeCore

final class ExcludeTests: XCTestCase {
    /// As much as a backup says that it has.
    func testDiskSizes() throws {
        let s = try Sandbox()
        try s.write("web/package.json", "{}")
        try s.write("web/node_modules/lib/index.js", random(5000))
        try s.write("web/src/deep/deeper/page.js", random(700))
        try s.write("notes/a.tmp", random(300))
        try s.write("notes/b.txt", random(20))
        try s.write("cache/x", random(9000))
        try s.write("web/cache/kept", random(1))
        try s.write(".hidden/file", random(40))
        symlink("b.txt", s.source + "/notes/link")
        s.config.exclude = ["*.tmp", "/cache"]
        s.config.skipRegenerable = true
        _ = try s.create()
        try s.backup()
        let total = try s.open().summary().bytes
        var found: [String: DiskSizes.Size] = [:]
        let sizes = DiskSizes(exclude: s.config.exclude, skipRegenerable: true)
        XCTAssertEqual(sizes.measure(s.source, depth: 2, cancelled: { false }) { found[$0] = $1 }, .init(bytes: total))
        XCTAssertEqual(total, 2 + 700 + 20 + 1 + 40)
        found = Dictionary(uniqueKeysWithValues: found.map { (String($0.key.dropFirst(s.source.count)), $0.value) })
        XCTAssertEqual(found, ["": .init(bytes: total), "/web": .init(bytes: 703), "/web/src": .init(bytes: 700), "/web/cache": .init(bytes: 1), "/notes": .init(bytes: 20),
                               "/.hidden": .init(bytes: 40), "/cache": .init(isExcluded: true), "/web/node_modules": .init(isExcluded: true)])
        // What macOS would ask about isn't touched.
        let careful = DiskSizes(exclude: s.config.exclude, skipRegenerable: true, avoid: { $0.hasSuffix("/web/src") })
        XCTAssertEqual(careful.measure(s.source, depth: 0, cancelled: { false }) { _, _ in }, .init(bytes: total - 700, isComplete: false))
        XCTAssertNil(sizes.measure(s.source, depth: 0, cancelled: { true }) { _, _ in })
        XCTAssertEqual(sizes.measure(s.source + "/never", depth: 0, cancelled: { false }) { _, _ in }, .init(isComplete: false))
    }

    func testRules() {
        let p = ExcludePatterns(["# comment", "*.log", "!keep.log", "/top", "cache/", "a/**/z", "docs/*.txt", "\\#hash", "f[0-9]?", "**/deep/x", "tail/**", "ø?"])
        for (path, folder, expected) in [
            ("x.log", false, true), ("d/x.log", false, true), ("d/keep.log", false, false), ("top", false, true), ("d/top", false, false),
            ("cache", true, true), ("cache", false, false), ("d/cache", true, true), ("a/z", false, true), ("a/b/c/z", false, true),
            ("docs/a.txt", false, true), ("docs/b/a.txt", false, false), ("#hash", false, true), ("f1x", false, true), ("fxx", false, false),
            ("q/deep/x", false, true), ("tail", true, false), ("tail/a", false, true), ("øå", false, true), ("øåå", false, false),
        ] { XCTAssertEqual(p.excludes(path, isFolder: folder), expected, path) }
    }

    func testDeveloperFolders() {
        let p = ExcludePatterns(DeveloperFolders.patterns)
        for path in ["web/node_modules", "vendor", "a/vendor", "app/.build", "App/obj", "App/bin/Debug", "bin/Release", "App/Bin/debug", "App/bin/x64/Release", "x64/Debug",
                     "a/ARM64/Release", ".vs", "a/TestResults", "go/pkg/mod", "me/go/pkg/mod", "py/.venv", "venv", "a/__pycache__", "py/tool.egg-info"] {
            XCTAssertTrue(p.excludes(path, isFolder: true), path)
            XCTAssertFalse(p.excludes(path, isFolder: false), "only folders: \(path)")
        }
        for path in ["bin", "App/bin", "bin/tools", "internal/debug", "src/release", "Release", "packages", "app/pkg", "app/pkg/mod", "cabin/Debug", "x64", "env", "py/env"] {
            XCTAssertFalse(p.excludes(path, isFolder: true), path)
        }

        let mine = [".DS_Store", "vendor/", "!/tools/vendor/"]
        let all = DeveloperFolders.adding(to: mine)
        XCTAssertEqual(all.count, mine.count + DeveloperFolders.patterns.count - 1, "vendor/ was there already")
        XCTAssertFalse(ExcludePatterns(all).excludes("tools/vendor", isFolder: true), "an exception still counts")
        XCTAssertEqual(DeveloperFolders.adding(to: all), all)
    }

    /// Random patterns on random trees must give the same answer as git itself.
    func testMoreThanTwoStars() {
        for stars in ["**", "***", "****"] {
            let p = ExcludePatterns(["/" + stars, "!keep/", "x/" + stars + "/y"])
            XCTAssertTrue(p.excludes("a/b/c", isFolder: false), stars)
            XCTAssertFalse(p.excludes("keep", isFolder: true), stars)
            XCTAssertTrue(p.excludes("keep/a", isFolder: false), stars)
            XCTAssertTrue(ExcludePatterns(["x/" + stars + "/y"]).excludes("x/1/2/y", isFolder: false), stars)
        }
    }

    func testAgreesWithGit() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else { throw XCTSkip("git isn't installed") }
        rounds(40) { _ in try self.compareWithGit() }
    }

    private func compareWithGit() throws {
        var rng = SystemRandomNumberGenerator()
        let names = ["a", "b", "ab", "abc", "a.b", "x-1", "[a]", "a b", "!a", "#b"]
        let bits = ["a", "b", "c", "*", "?", "**", "[ab]", "[!a]", "[a-c]", ".", "\\*", "\\[", " ", "x-1", "#", "!"]
        do {
            let s = try Sandbox()
            try Sandbox.shell("/usr/bin/git", "init", "-q", s.source)
            try Sandbox.shell("/usr/bin/git", "-C", s.source, "config", "core.ignorecase", "false")
            for _ in 0..<40 {
                let path = (0..<Int.random(in: 1...4, using: &rng)).map { _ in names.randomElement(using: &rng)! }.joined(separator: "/")
                try? s.write(path, "x")
            }
            let patterns = (0..<Int.random(in: 1...6, using: &rng)).map { _ -> String in
                let parts = (0..<Int.random(in: 1...3, using: &rng)).map { _ in
                    (0..<Int.random(in: 1...3, using: &rng)).map { _ in bits.randomElement(using: &rng)! }.joined()
                }
                return (Int.random(in: 0..<4, using: &rng) == 0 ? "!" : "") + (Int.random(in: 0..<5, using: &rng) == 0 ? "/" : "")
                    + parts.joined(separator: "/") + (Int.random(in: 0..<5, using: &rng) == 0 ? "/" : "")
            }
            try Data(patterns.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: s.source + "/.git/info/exclude"))
            let git = Set(try Sandbox.shell("/usr/bin/git", "-C", s.source, "-c", "core.excludesFile=/dev/null", "ls-files", "-o", "-z", "--exclude-standard")
                .split(separator: "\0").map(String.init))
            let mine = ExcludePatterns(patterns)
            var kept: Set<String> = []
            func visit(_ relative: String) throws {
                for n in try Disk.list(s.source + "/" + relative) where !(relative.isEmpty && n == ".git") {
                    let r = relative.isEmpty ? n : relative + "/" + n
                    let folder = try Disk.status(s.source + "/" + r).kind == S_IFDIR
                    if mine.excludes(r, isFolder: folder) { continue }
                    if folder { try visit(r) } else { kept.insert(r) }
                }
            }
            try visit("")
            XCTAssertEqual(kept, git, "patterns \(patterns): only here \(kept.subtracting(git).sorted()), only git \(git.subtracting(kept).sorted())")
        }
    }
}
