import Foundation

/// Patterns with the rules of .gitignore: the last match wins, `!` brings something back,
/// a trailing `/` matches only folders, and a slash elsewhere ties the pattern to the source folder.
struct ExcludePatterns {
    private struct Pattern {
        var parts: [[UInt8]]  // split at "/"; "**" stays whole
        var negated: Bool
        var folderOnly: Bool
        var anchored: Bool
    }

    private var patterns: [Pattern] = []

    init(_ lines: [String]) { self.init(lines: lines.map { Array($0.utf8) }) }

    /// The contents of a .gitignore file.
    init(file: Data) {
        let mark: [UInt8] = [0xEF, 0xBB, 0xBF]  // some Windows editors start a file with it
        self.init(lines: (file.starts(with: mark) ? file.dropFirst(3) : file).split(separator: 10).map(Array.init))
    }

    private init(lines: [[UInt8]]) {
        for line in lines {
            var p = line
            if p.last == 13 { p.removeLast() }
            while p.last == 32 && !(p.count >= 2 && p[p.count - 2] == 92) { p.removeLast() }
            if p.isEmpty || p[0] == 35 { continue }  // "#"
            var negated = false
            if p[0] == 33 { negated = true; p.removeFirst() }  // "!"
            var folderOnly = false
            if p.last == 47 { folderOnly = true; p.removeLast() }
            let anchored = p.contains(47)
            if p.first == 47 { p.removeFirst() }
            guard !p.isEmpty else { continue }
            // To git, more than two stars are the same as two.
            var parts = p.split(separator: 47).map { $0.count > 2 && $0.allSatisfy { $0 == 42 } ? Self.doubleStar : Array($0) }
            // Nor do several in a row mean more than one.
            for i in parts.indices.dropFirst().reversed() where parts[i] == Self.doubleStar && parts[i - 1] == Self.doubleStar { parts.remove(at: i) }
            patterns.append(Pattern(parts: parts, negated: negated, folderOnly: folderOnly, anchored: anchored))
        }
    }

    /// `path` is relative to the source folder. As in git, nothing inside an excluded folder
    /// is looked at, so it can't be brought back with `!`.
    func excludes(_ path: String, isFolder: Bool) -> Bool {
        decides(path.utf8.split(separator: 47).map(Array.init)[...], isFolder: isFolder) ?? false
    }

    /// Whether these patterns leave it out or, with `!`, keep it. Nil when none of them is about it.
    func decides(_ path: ArraySlice<[UInt8]>, isFolder: Bool) -> Bool? {
        guard let name = path.last else { return nil }
        for p in patterns.reversed() where isFolder || !p.folderOnly {
            let hit = p.anchored ? Self.match(p.parts, path) : Self.match(p.parts[0][...], name[...])
            if hit { return !p.negated }
        }
        return nil
    }

    private static let doubleStar: [UInt8] = [42, 42]

    /// Only goes back to the last "**", so that a pattern from somewhere else can't keep a backup busy.
    private static func match(_ pattern: [[UInt8]], _ path: ArraySlice<[UInt8]>) -> Bool {
        var p = 0, n = path.startIndex
        var star: Int?, retry = n
        while n < path.endIndex {
            if p < pattern.count {
                if pattern[p] == doubleStar {
                    star = p; retry = n; p += 1
                    continue
                }
                if match(pattern[p][...], path[n][...]) { p += 1; n += 1; continue }
            }
            guard let s = star else { return false }
            retry += 1
            p = s + 1
            n = retry
        }
        return p == pattern.count
    }

    /// Matches one name against *, ?, [a-z] and backslash escapes.
    private static func match(_ pattern: ArraySlice<UInt8>, _ name: ArraySlice<UInt8>) -> Bool {
        var p = pattern.startIndex, n = name.startIndex
        var star: Int?, retry = n
        while n < name.endIndex {
            if p < pattern.endIndex {
                if pattern[p] == 42 { star = p; retry = n; p += 1; continue }
                if let next = matchOne(pattern, p, name[n]) {
                    p = next
                    // "?" stands for a character, which can be several bytes.
                    n += 1
                    if pattern[next - 1] == 63 && (next < 2 + pattern.startIndex || pattern[next - 2] != 92) {
                        while n < name.endIndex && name[n] & 0xC0 == 0x80 { n += 1 }
                    }
                    continue
                }
            }
            guard let s = star else { return false }
            retry += 1
            p = s + 1
            n = retry
        }
        while p < pattern.endIndex && pattern[p] == 42 { p += 1 }
        return p == pattern.endIndex
    }

    /// The position after the element at `p` if it matches `c`.
    private static func matchOne(_ pattern: ArraySlice<UInt8>, _ p: Int, _ c: UInt8) -> Int? {
        switch pattern[p] {
        case 63: return p + 1
        case 92 where p + 1 < pattern.endIndex: return pattern[p + 1] == c ? p + 2 : nil
        case 91:  // "["
            var i = p + 1
            var negated = false
            if i < pattern.endIndex, pattern[i] == 33 || pattern[i] == 94 { negated = true; i += 1 }
            var hit = false, first = true
            while i < pattern.endIndex, first || pattern[i] != 93 {
                first = false
                if pattern[i] == 92, i + 1 < pattern.endIndex { i += 1 }
                let low = pattern[i]
                if i + 2 < pattern.endIndex, pattern[i + 1] == 45, pattern[i + 2] != 93 {
                    if low <= c && c <= pattern[i + 2] { hit = true }
                    i += 3
                } else {
                    if low == c { hit = true }
                    i += 1
                }
            }
            guard i < pattern.endIndex else { return c == 91 ? p + 1 : nil }  // no "]": a plain "["
            return hit != negated ? i + 1 : nil
        default: return pattern[p] == c ? p + 1 : nil
        }
    }
}

/// What the patterns of a backup leave out of one folder and, if it uses them, the .gitignore files in
/// that folder and the ones it is in. Those only count in a git repository, and only for folders. A
/// repository always stays, also one that is somewhere in a folder that git ignores.
struct FolderRules {
    enum Reason: Equatable {
        case pattern
        /// With the folder that the file is in.
        case gitignore(String)
    }

    /// Someone who keeps their settings in git can have a repository here with "*" in its .gitignore. That
    /// would leave out nearly everything.
    static var home = NSHomeDirectory()

    private let patterns: ExcludePatterns
    private let skipRegenerable: Bool
    private var useGitignore: Bool
    private var isInRepository = false
    private var path: [[UInt8]] = []
    private var siblings: Set<String> = []
    /// `depth` is how many folders of `path` lead to the one that the file is in.
    private var files: [(patterns: ExcludePatterns, depth: Int, folder: String)] = []
    /// In a folder that git ignores: which .gitignore says so, how deep that folder is, and the repositories
    /// in it. Only those are backed up, with the folders on the way there.
    private var ignored: (by: String, depth: Int, repositories: [String])?

    var isIgnored: Bool { ignored != nil }
    /// The same, for the folder that the .gitignore names, and not for the ones in it.
    var isIgnoredItself: Bool { ignored?.depth == path.count }

    /// For a source. The folders that it is in don't count: someone chose this one.
    init(exclude: [String], skipRegenerable: Bool, useGitignore: Bool) {
        patterns = ExcludePatterns(exclude)
        self.skipRegenerable = skipRegenerable
        self.useGitignore = useGitignore
    }

    /// Adds the .gitignore of this folder. `names` is everything in it.
    func reading(_ folder: String, names: Set<String>) -> FolderRules {
        guard useGitignore else { return self }
        var new = self
        new.siblings = names
        // A repository in another one has its own rules.
        if names.contains(".git") { (new.isInRepository, new.files, new.ignored) = (true, [], nil) }
        if new.isInRepository, !new.isIgnored, names.contains(".gitignore"), folder != Self.home, let rules = Self.load(Disk.join(folder, ".gitignore")) {
            new.files.append((rules, path.count, folder))
        }
        return new
    }

    /// For a folder in this one that isn't left out. `folder` is where it is.
    func inside(_ name: String, at folder: String) -> FolderRules {
        var new = self
        new.path.append(Array(name.utf8))
        new.siblings = []
        // What is in there belongs to git. A branch can be called "build", and "logs" isn't a log.
        if name == ".git" { (new.useGitignore, new.files) = (false, []) }
        if !isIgnored, let file = ignoring(name, isFolder: true), patterns.decides(new.path[...], isFolder: true) == nil {
            new.ignored = (file, new.path.count, repositories(in: folder, new.path))
        }
        return new
    }

    /// The rules in a folder that is somewhere in `source`, with everything on the way there.
    func inside(_ folder: String, of source: String) -> FolderRules {
        var rules = self, here = source
        for name in folder.dropFirst(source.count).split(separator: "/").map(String.init) {
            if useGitignore { rules = rules.reading(here, names: Set([".git", ".gitignore"].filter { Disk.exists(Disk.join(here, $0)) })) }
            here = Disk.join(here, name)
            rules = rules.inside(name, at: here)
        }
        return rules
    }

    /// Why something in this folder is left out, or nil when it isn't. `path` is where it is. A pattern of
    /// the backup counts for more than any .gitignore, so "!/data/" keeps that.
    func leavesOut(_ name: String, at path: String, isFolder: Bool) -> Reason? {
        let place = self.path + [Array(name.utf8)], isOut = patterns.decides(place[...], isFolder: isFolder)
        if isOut == true { return .pattern }
        if let ignored {  // As in git, "!" brings nothing back in there.
            return isFolder && ignored.repositories.contains { $0 == path || $0.hasPrefix(path + "/") } ? nil : .gitignore(ignored.by)
        }
        if isFolder && skipRegenerable && Regenerable.matches(name, at: path, siblings: siblings) { return nil }
        // Only folders, such as build output. A single file takes little room, and it can be a key or a
        // database that is nowhere else. Another repository isn't left out either: the one around it
        // ignores it because it has commits of its own, and those may not be anywhere else yet.
        guard isOut == nil, isFolder, let file = ignoring(name, isFolder: true), repositories(in: path, place, onlyOne: true).isEmpty else { return nil }
        return .gitignore(file)
    }

    /// The .gitignore because of which only the repositories in `folder` are backed up. These are the rules for what is in it.
    func leavesOutMost(of folder: String) -> String? { ignored.flatMap { $0.repositories.contains(folder) ? nil : $0.by } }

    /// The folder itself, or the repositories in it that nothing else leaves out. It doesn't look further inside
    /// those, or inside hidden folders such as `.terraform` and `.spm` where tools keep downloaded clones.
    private func repositories(in folder: String, _ place: [[UInt8]], onlyOne: Bool = false) -> [String] {
        guard let names = try? Disk.list(folder), let here = try? Disk.status(folder) else { return Disk.exists(Disk.join(folder, ".git")) ? [folder] : [] }
        if names.contains(".git") { return [folder] }
        if place.last?.first == 46 { return [] }
        let siblings = Set(names)
        var found: [String] = []
        for name in names where found.isEmpty || !onlyOne {
            let path = Disk.join(folder, name), place = place + [Array(name.utf8)]
            guard let s = try? Disk.status(path), s.kind == S_IFDIR, !s.isCloudOnly, s.st_dev == here.st_dev,
                patterns.decides(place[...], isFolder: true) != true,
                !(skipRegenerable && Regenerable.matches(name, at: path, siblings: siblings)) else { continue }
            found += repositories(in: path, place, onlyOne: onlyOne)
        }
        return found
    }

    /// The folder with the .gitignore that makes git ignore this.
    func ignoring(_ name: String, isFolder: Bool) -> String? {
        if files.isEmpty || name == ".git" { return nil }
        let path = path + [Array(name.utf8)]
        for file in files.reversed() {
            if let isOut = file.patterns.decides(path[file.depth...], isFolder: isFolder) { return isOut ? file.folder : nil }
        }
        return nil
    }

    /// As git, this doesn't follow a link. When it can't be read, nothing is left out because of it.
    private static func load(_ path: String) -> ExcludePatterns? {
        guard let s = try? Disk.status(path), s.kind == S_IFREG, !s.isCloudOnly, s.st_size <= 10 << 20,
            let file = try? File(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK), let data = try? file.read(at: 0, count: Int(s.st_size)) else { return nil }
        return ExcludePatterns(file: data)
    }
}

/// Patterns for build output, downloaded packages and editor state: Visual Studio, Go, Swift,
/// Node and Python.
public enum DeveloperFolders {
    /// .NET builds into bin/Debug and bin/Release, with obj next to bin, and C++ into x64/Debug
    /// and the like. A "bin", "debug", "release" or "packages" anywhere else is often somebody's
    /// own work, so those names alone aren't enough.
    public static let patterns = ["node_modules/", "vendor/", ".build/", "[Oo]bj/"]
        + ["[Bb]in", "x64", "x86", "[Aa][Rr][Mm]64"].flatMap { ["**/\($0)/[Dd]ebug/", "**/\($0)/[Rr]elease/"] }
        + [".vs/", "[Tt]est[Rr]esults/", "**/go/pkg/mod/"]
        + [".venv/", "venv/", "__pycache__/", ".tox/", ".nox/", ".pytest_cache/", ".mypy_cache/", ".ruff_cache/", ".ipynb_checkpoints/", "*.egg-info/"]

    /// Adds what isn't there yet. It goes before the first "!" rule, so that exceptions someone
    /// made still count.
    public static func adding(to existing: [String]) -> [String] {
        var result = existing
        result.insert(contentsOf: patterns.filter { !existing.contains($0) }, at: existing.firstIndex { $0.hasPrefix("!") } ?? existing.count)
        return result
    }
}

/// Folders that a tool can recreate. A name alone is never enough, since "build" or "vendor"
/// can hold real work: the project file that recreates it must be there too.
enum Regenerable {
    private static let rules: [String: [String]] = [
        "node_modules": ["package.json"],
        "vendor": ["composer.json", "go.mod", "Gemfile"],
        "target": ["Cargo.toml", "pom.xml"],
        "build": ["build.gradle", "build.gradle.kts", "pubspec.yaml"],
        ".gradle": ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"],
        ".build": ["Package.swift"],
        "Pods": ["Podfile"],
        ".next": ["package.json"],
        ".nuxt": ["package.json"],
        ".dart_tool": ["pubspec.yaml"],
        ".pio": ["platformio.ini"],
        ".piolibdeps": ["platformio.ini"],
        "managed_components": ["dependencies.lock", "idf_component.yml"],
    ]

    static func matches(_ name: String, at path: String, siblings: Set<String>) -> Bool {
        if let markers = rules[name], markers.contains(where: siblings.contains) { return true }
        switch name {
        case "__pycache__": return true
        case ".venv", "venv", "env", "ENV": return Disk.exists(path + "/pyvenv.cfg")
        case ".terraform":
            return siblings.contains(".terraform.lock.hcl") || siblings.contains { $0.hasSuffix(".tf") || $0.hasSuffix(".tf.json") }
        case ".spm": return Disk.exists(path + "/workspace-state.json") && Disk.exists(path + "/checkouts")
        case "DerivedData":
            if path.hasSuffix("/Library/Developer/Xcode/DerivedData") { return true }
            if siblings.contains(where: { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }) { return true }
            return Disk.exists(path + "/ModuleCache.noindex") || Disk.exists(path + "/SourcePackages")
        default: return hasCacheTag(path)
        }
    }

    /// The common way for tools to mark a cache folder: https://bford.info/cachedir/
    private static func hasCacheTag(_ path: String) -> Bool {
        guard let tag = try? File(path + "/CACHEDIR.TAG", O_RDONLY | O_NOFOLLOW | O_NONBLOCK),
            let start = try? tag.readUpTo(43) else { return false }
        return start == Data("Signature: 8a477f597d28d172789f06886806bc55".utf8)
    }
}
