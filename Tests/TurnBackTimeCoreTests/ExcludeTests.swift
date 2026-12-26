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

    /// The same with .gitignore files in several folders.
    func testGitignoreAgreesWithGit() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else { throw XCTSkip("git isn't installed") }
        rounds(40) { _ in try self.compareWithGit(files: true) }
    }

    /// In a backup, in the sizes of the folder picker, and in what Finder is told.
    func testGitignore() throws {
        let s = try Sandbox()
        let kept = ["app/.gitignore", "app/.git/logs/HEAD", "app/.git/refs/heads/build/one", "app/.git/HEAD", "app/main.c", "app/sub/.gitignore", "app/sub/build/kept",
                    "app/docs/top/x", "app/data/x", "loose/.gitignore", "loose/a/x", "loose/app/.gitignore", "loose/app/a/x",
                    // Single files, whatever a .gitignore says.
                    "app/a.log", "app/.env", "app/sub/b.log", "app/venv/.gitignore", "app/venv/python"]
        let left = ["app/build/out", "app/build/deep/.env", "app/sub/cache/x", "app/sub/secret/x", "app/top/x", "app/venv/lib/x"]
        for f in kept + left { try s.write(f, f) }
        try s.write("app/.gitignore", "\u{FEFF}*.log\r\nbuild/\r\n.env\r\n/top\r\n.git\r\ncache\r\ndata\r\n")
        try s.write("app/sub/.gitignore", "!build/\nsecret")
        try s.write("app/venv/.gitignore", "*\n")
        for f in ["loose", "loose/app"] { try s.write(f + "/.gitignore", "a") }  // no repository
        _ = try s.create()
        XCTAssertFalse(s.config.useGitignore)
        func backedUp() throws -> Set<String> {
            let repo = try s.open()
            return Set((kept + left).filter { repo.present(at: s.source + "/" + $0) != nil })
        }
        try s.backup()
        XCTAssertEqual(try backedUp(), Set(kept + left), "off unless someone turns it on")

        s.config.useGitignore = true
        s.config.exclude = ["!/app/data/"]
        try s.home.save(s.config)
        let report = try s.backup()
        XCTAssertEqual(try backedUp(), Set(kept))
        XCTAssertEqual(Set(report.ignored.map { String($0.dropFirst(s.source.count + 1)) }), ["app/build", "app/sub/cache", "app/sub/secret", "app/top", "app/venv/lib"])
        XCTAssertEqual(report.warnings, [])

        let sizes = DiskSizes(exclude: s.config.exclude, skipRegenerable: true, useGitignore: true)
        var found: [String: DiskSizes.Size] = [:]
        let bytes = try kept.reduce(0) { $0 + (try Disk.status(s.source + "/" + $1).st_size) }
        XCTAssertEqual(sizes.measure(s.source, depth: 3, cancelled: { false }) { found[$0] = $1 }, .init(bytes: bytes))
        XCTAssertEqual(found[s.source + "/app/build"], .init(isExcluded: true))
        // Measured on its own, the rules from above it still count.
        let sub = s.source + "/app/sub"
        XCTAssertEqual(sizes.measure(sub, in: s.source, depth: 0, cancelled: { false }) { _, _ in }, found[sub])
        XCTAssertGreaterThan(try XCTUnwrap(sizes.measure(sub, depth: 0, cancelled: { false }) { _, _ in }).bytes, try XCTUnwrap(found[sub]).bytes)

        for f in kept { XCTAssertEqual(s.config.coverage(of: s.source + "/" + f), .included, f) }
        for f in left { XCTAssertNotEqual(s.config.coverage(of: s.source + "/" + f), .included, f) }
        XCTAssertEqual(s.config.coverage(of: sub + "/cache/x"), .leftOut("“cache” is ignored by the .gitignore in “app”"))
    }

    /// A repository around many others ignores all of them, often with "/*/". They hold commits and changes
    /// that may be nowhere else.
    func testRepositoriesInAnIgnoredFolder() throws {
        let s = try Sandbox()
        let kept = ["work/.git/HEAD", "work/.gitignore", "work/one/.git/HEAD", "work/one/a", "work/one/src/b", "work/one/.gitignore",
                    "work/tree/.git", "work/tree/build/c", "work/one/inner/.git/HEAD", "work/one/inner/d", "work/one/inner/out/e",
                    // Deeper in an ignored folder, with rules of its own again, or a hidden folder that is a repository itself.
                    "work/sdk/a/app/.git/HEAD", "work/sdk/a/app/main.c", "work/sdk/a/app/build/kept", "work/sdk/a/app/.gitignore", "work/sdk/lib/.git",
                    "work/.dotfiles/.git/HEAD", "work/.dotfiles/rc",
                    "work/one/main.tf", "work/one/dependencies.lock", "work/one/platformio.ini"]
        let left = ["work/one/out/x", "work/plain/x", "work/sdk/x", "work/sdk/.env", "work/sdk/a/x", "work/sdk/a/b/x", "work/sdk/li/x", "work/sdk/a/app/tmp/x",
                    // Downloaded again by a tool, in a hidden cache folder, or left out by a pattern.
                    "work/web/package.json", "work/web/node_modules/lib/.git/HEAD", "work/old/mine/.git/HEAD",
                    "work/.cache/pkg/.git/HEAD", "work/one/build/DerivedData/SourcePackages/checkouts/dep/.git/HEAD",
                    "work/one/.terraform/modules/m/.git/HEAD", "work/one/managed_components/c/.git/HEAD", "work/one/.pio/libdeps/l/.git/HEAD",
                    "work/one/.spm/workspace-state.json", "work/one/.spm/checkouts/s/.git/HEAD"]
        for f in kept + left { try s.write(f, f) }
        try s.write("work/.gitignore", "/*/\nbuild/")
        try s.write("work/one/.gitignore", "out/\ninner\nbuild/\n.terraform/\nmanaged_components/\n.pio/\n.spm/")
        try s.write("work/sdk/a/app/.gitignore", "tmp")
        s.config.useGitignore = true
        s.config.exclude = ["mine/", "!.env", "!/work/sdk/a/b/"]
        _ = try s.create()
        let report = try s.backup(), repo = try s.open()
        XCTAssertEqual(Set((kept + left).filter { repo.present(at: s.source + "/" + $0) != nil }), Set(kept))
        XCTAssertEqual(report.ignored.map { String($0.dropFirst(s.source.count + 1)) }.sorted(),
                       ["work/.cache", "work/old", "work/one/build", "work/one/out", "work/plain", "work/sdk", "work/sdk/a/app/tmp", "work/web"], "each once")
        for f in ["work/web", "work/old", "work/sdk/li", "work/sdk/a/b"] { XCTAssertNil(repo.present(at: s.source + "/" + f), f) }
        for f in kept + ["work/sdk/a/app", "work/sdk/lib"] { XCTAssertEqual(s.config.coverage(of: s.source + "/" + f), .included, f) }
        for f in left { XCTAssertNotEqual(s.config.coverage(of: s.source + "/" + f), .included, f) }
        for f in ["sdk", "sdk/a"] {
            XCTAssertEqual(s.config.coverage(of: s.source + "/work/" + f),
                           .leftOut("“\((f as NSString).lastPathComponent)” is ignored by the .gitignore in “work”, apart from the repositories in it"))
        }
        let bytes = try kept.reduce(0) { $0 + (try Disk.status(s.source + "/" + $1).st_size) }
        let sizes = DiskSizes(exclude: s.config.exclude, skipRegenerable: true, useGitignore: true)
        var found: [String: DiskSizes.Size] = [:]
        XCTAssertEqual(sizes.measure(s.source, depth: 9, cancelled: { false }) { found[$0] = $1 }, .init(bytes: bytes))
        XCTAssertEqual(sizes.measure(s.source + "/work/sdk/a", in: s.source, depth: 0, cancelled: { false }) { _, _ in }, found[s.source + "/work/sdk/a"], "on its own")
        // What someone leaves out themselves stays out, also when it is a repository.
        s.config.exclude = ["/work/one/", "/work/sdk/a/"]
        try s.home.save(s.config)
        try s.backup()
        for f in ["one", "sdk/a"] { XCTAssertNil(try s.open().present(at: s.source + "/work/" + f), f) }
        XCTAssertNotNil(try s.open().present(at: s.source + "/work/sdk/lib"))
    }

    /// Someone who keeps their settings in git can have "*" there.
    func testGitignoreOfTheHomeFolder() throws {
        let s = try Sandbox()
        FolderRules.home = s.source
        defer { FolderRules.home = NSHomeDirectory() }
        for f in [".git/HEAD", "letters/one", "app/x/one", "app/y/one"] { try s.write(f, f) }
        try s.write(".gitignore", "*")
        try s.write("app/.gitignore", "y")
        s.config.useGitignore = true
        _ = try s.create()
        XCTAssertEqual(try s.backup().ignored, [s.source + "/app/y"])
        XCTAssertNotNil(try s.open().present(at: s.source + "/letters/one"))
    }

    /// One that can't be used leaves nothing out, and isn't waited for.
    func testStrangeGitignore() throws {
        let s = try Sandbox()
        try s.write(".git/HEAD", "")
        try s.write("rules", "x")
        for f in ["link", "folder", "pipe", "closed", "strange"] { try s.write(f + "/x/one", f) }
        symlink("../rules", s.source + "/link/.gitignore")
        mkdir(s.source + "/folder/.gitignore", 0o755)
        mkfifo(s.source + "/pipe/.gitignore", 0o644)
        try s.write("closed/.gitignore", "x")
        chmod(s.source + "/closed/.gitignore", 0)
        try Data([0xFF, 0xFE, 0, 10, 47, 10, 33, 10, 91, 10, 92]).write(to: URL(fileURLWithPath: s.source + "/strange/.gitignore"))
        s.config.useGitignore = true
        _ = try s.create()
        let report = try s.backup()
        XCTAssertEqual(report.ignored, [])
        XCTAssertEqual(report.warnings.count, 1, "\(report.warnings)")  // that one file can't be backed up
        for f in ["link", "folder", "pipe", "closed", "strange"] { XCTAssertNotNil(try s.open().present(at: s.source + "/\(f)/x/one"), f) }
    }

    /// Such patterns can come with anybody's project.
    func testPatternThatTakesLong() {
        let deep = Array(repeating: "a", count: 400).joined(separator: "/")
        let p = ExcludePatterns([Array(repeating: "**/a", count: 60).joined(separator: "/") + "/b", String(repeating: "**/", count: 80) + "c", "a/**/**", "x/**/**/y"])
        let start = Date()
        XCTAssertFalse(p.excludes("z/" + deep, isFolder: false))
        XCTAssertTrue(p.excludes(deep, isFolder: false))
        XCTAssertFalse(p.excludes("a", isFolder: true))
        XCTAssertTrue(p.excludes("x/y", isFolder: false))
        XCTAssertLessThan(-start.timeIntervalSinceNow, 2)
    }

    private func compareWithGit(files: Bool = false) throws {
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
            func random() -> [String] { (0..<Int.random(in: 1...6, using: &rng)).map { _ -> String in
                let parts = (0..<Int.random(in: 1...3, using: &rng)).map { _ in
                    (0..<Int.random(in: 1...3, using: &rng)).map { _ in bits.randomElement(using: &rng)! }.joined()
                }
                return (Int.random(in: 0..<4, using: &rng) == 0 ? "!" : "") + (Int.random(in: 0..<5, using: &rng) == 0 ? "/" : "")
                    + parts.joined(separator: "/") + (Int.random(in: 0..<5, using: &rng) == 0 ? "/" : "")
            } }
            let patterns = files ? [] : random()
            var written: [String: [String]] = [:]
            for folder in files ? ["", "a", "b", "ab", "a/b", "a/a", "b/a/ab"] : [] where folder.isEmpty || Int.random(in: 0..<3, using: &rng) > 0 {
                guard (try? Disk.status(s.source + "/" + folder).kind) == S_IFDIR else { continue }
                written[folder] = random()
                try s.write((folder.isEmpty ? "" : folder + "/") + ".gitignore", written[folder]!.joined(separator: "\n"))
            }
            try Data(patterns.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: s.source + "/.git/info/exclude"))
            let git = Set(try Sandbox.shell("/usr/bin/git", "-C", s.source, "-c", "core.excludesFile=/dev/null", "ls-files", "-o", "-z", "--exclude-standard")
                .split(separator: "\0").map(String.init))
            var kept: Set<String> = []
            func visit(_ relative: String, _ rules: FolderRules) throws {
                let path = relative.isEmpty ? s.source : s.source + "/" + relative, names = try Disk.list(path)
                let rules = rules.reading(path, names: Set(names))
                for n in names where !(relative.isEmpty && n == ".git") {
                    let r = relative.isEmpty ? n : relative + "/" + n
                    let folder = try Disk.status(s.source + "/" + r).kind == S_IFDIR
                    if files ? rules.ignoring(n, isFolder: folder) != nil : rules.leavesOut(n, at: path + "/" + n, isFolder: folder) != nil { continue }
                    if folder { try visit(r, rules.inside(n, at: path + "/" + n)) } else { kept.insert(r) }
                }
            }
            try visit("", FolderRules(exclude: patterns, skipRegenerable: false, useGitignore: files))
            XCTAssertEqual(kept, git, "patterns \(patterns) \(written): only here \(kept.subtracting(git).sorted()), only git \(git.subtracting(kept).sorted())")
        }
    }
}
