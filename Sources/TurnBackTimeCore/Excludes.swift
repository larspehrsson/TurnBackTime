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

    init(_ lines: [String]) {
        for line in lines {
            var p = Array(line.utf8)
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
            let parts = p.split(separator: 47).map { $0.count > 2 && $0.allSatisfy { $0 == 42 } ? Self.doubleStar : Array($0) }
            patterns.append(Pattern(parts: parts, negated: negated, folderOnly: folderOnly, anchored: anchored))
        }
    }

    /// `path` is relative to the source folder. As in git, nothing inside an excluded folder
    /// is looked at, so it can't be brought back with `!`.
    func excludes(_ path: String, isFolder: Bool) -> Bool {
        guard !patterns.isEmpty else { return false }
        let parts = path.utf8.split(separator: 47).map(Array.init)
        guard let name = parts.last else { return false }
        for p in patterns.reversed() where isFolder || !p.folderOnly {
            let hit = p.anchored ? Self.match(p.parts[...], parts[...]) : Self.match(p.parts[0][...], name[...])
            if hit { return !p.negated }
        }
        return false
    }

    private static let doubleStar: [UInt8] = [42, 42]

    private static func match(_ pattern: ArraySlice<[UInt8]>, _ path: ArraySlice<[UInt8]>) -> Bool {
        guard let first = pattern.first else { return path.isEmpty }
        if first == doubleStar {
            let rest = pattern.dropFirst()
            if rest.isEmpty { return !path.isEmpty }
            return (0...path.count).contains { match(rest, path.dropFirst($0)) }
        }
        guard let part = path.first, match(first[...], part[...]) else { return false }
        return match(pattern.dropFirst(), path.dropFirst())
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
    ]

    static func matches(_ name: String, at path: String, siblings: Set<String>) -> Bool {
        if let markers = rules[name], markers.contains(where: siblings.contains) { return true }
        switch name {
        case "__pycache__": return true
        case ".venv", "venv", "env", "ENV": return Disk.exists(path + "/pyvenv.cfg")
        case "DerivedData":
            if path.hasSuffix("/Library/Developer/Xcode/DerivedData") { return true }
            return siblings.contains { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }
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
