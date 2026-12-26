import Foundation

extension BackupConfig {
    public enum Coverage: Equatable {
        case included
        /// In a source, but left out. Says why.
        case leftOut(String)
        case outside
    }

    /// Whether a backup includes this file or folder, going by the settings.
    public func coverage(of path: String) -> Coverage {
        let path = Disk.settle(path)
        guard let source = sources.first(where: { $0 == path || $0 == "/" || path.hasPrefix($0 + "/") }) else { return .outside }
        var rules = FolderRules(exclude: exclude, skipRegenerable: skipRegenerable, useGitignore: useGitignore), here = source
        for name in path.dropFirst(source.count).split(separator: "/").map(String.init) {
            let parent = here
            here = Disk.join(here, name)
            let siblings = useGitignore || skipRegenerable ? Set((try? Disk.list(parent)) ?? []) : []
            rules = rules.reading(parent, names: siblings)
            var s = stat()
            let isFolder = here != path || lstat(here, &s) == 0 && s.kind == S_IFDIR
            if excludedPaths.contains(here) { return .leftOut("“\(name)” is unticked in the folders of this backup") }
            switch rules.leavesOut(name, at: here, isFolder: isFolder) {
            case .pattern: return .leftOut("“\(name)” matches one of the exclusions")
            case .gitignore(let folder): return .leftOut("“\(name)” is ignored by the .gitignore in “\((folder as NSString).lastPathComponent)”")
            case nil: break
            }
            if isFolder && skipRegenerable && Regenerable.matches(name, at: here, siblings: siblings) {
                return .leftOut("“\(name)” is a folder that can be recreated")
            }
            if isFolder { rules = rules.inside(name, at: here) }
        }
        if let folder = rules.leavesOutMost(of: path) {
            return .leftOut("“\((path as NSString).lastPathComponent)” is ignored by the .gitignore in “\((folder as NSString).lastPathComponent)”, apart from the repositories in it")
        }
        return .included
    }

    /// These settings without some files and folders in the sources.
    public func leavingOut(_ paths: [String]) -> BackupConfig {
        var new = self
        new.excludedPaths = Set(excludedPaths.filter { old in !paths.contains { old.hasPrefix($0 + "/") } } + paths).sorted()
        return new
    }

    /// The pattern that excludes this file or folder, or nil when it isn't inside a source or is already left out.
    public func excludePattern(for path: String, isFolder: Bool) -> String? {
        guard !path.contains("\n"), !path.contains("\r"),
            let source = sources.first(where: { $0 == "/" ? path != "/" : path.hasPrefix($0 + "/") }) else { return nil }
        let parts = path.dropFirst(source == "/" ? 0 : source.count).split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return nil }
        let patterns = ExcludePatterns(exclude)
        var here = source, rel = ""
        for (i, part) in parts.enumerated() {
            here = Disk.join(here, part)
            rel = rel.isEmpty ? part : rel + "/" + part
            let folder = i < parts.count - 1 || isFolder
            if excludedPaths.contains(here) || patterns.excludes(rel, isFolder: folder) { return nil }
        }
        return "/" + Self.escapePattern(rel, isFolder: isFolder)
    }

    private static func escapePattern(_ relative: String, isFolder: Bool) -> String {
        var out = ""
        for ch in relative {
            if ch == "\\" || ch == "*" || ch == "?" || ch == "[" { out.append("\\") }
            out.append(ch)
        }
        if !isFolder && out.hasSuffix(" ") {
            out.removeLast()
            out += "\\ "
        }
        if isFolder { out.append("/") }
        return out
    }

    /// These settings with a file or folder added to the exclusion patterns.
    public func excluding(_ path: String, isFolder: Bool) -> BackupConfig {
        guard let pattern = excludePattern(for: path, isFolder: isFolder) else { return self }
        var new = self
        new.exclude.append(pattern)
        return new
    }

    /// These settings with some folders ticked as well. Nil when that isn't enough to include them,
    /// because of an exclusion for example.
    public func including(_ folders: [String]) -> BackupConfig? {
        var selection = FolderSelection(included: sources, excluded: excludedPaths), isKnown = true
        let folders = folders.map(Disk.settle)
        // A backup never contains itself.
        guard !folders.contains(where: { $0 == destination || $0.hasPrefix(destination + "/") }) else { return nil }
        for folder in folders where selection.state(of: folder) != .on {
            // Ticking a folder in an unticked one unticks what is next to it, so that has to be known.
            selection.toggle(folder) { parent in
                guard let names = try? Disk.list(parent) else { isKnown = false; return [] }
                return names.map { Disk.join(parent, $0) }
            }
        }
        var new = self
        (new.sources, new.excludedPaths) = (selection.included.sorted(), selection.excluded.sorted())
        return isKnown && folders.allSatisfy { new.coverage(of: $0) == .included } ? new : nil
    }
}

extension Repository {
    /// What is in the backup now, or a folder that one of the sources is in. The size of a folder is
    /// in `folderSizes`, by its node.
    public func present(at path: String) -> (node: Int64, isFolder: Bool, size: Int64)? {
        guard let (node, _) = try? find(Disk.settle(path)),
            let last = try? catalog.db.query("SELECT kind, size, ended_run FROM versions WHERE node=? ORDER BY id DESC LIMIT 1", [.int(node)], { ($0.int(0), $0.int(1), $0.isNull(2)) }) else { return nil }
        guard let (kind, size, isCurrent) = last.first else { return (node, true, 0) }
        return isCurrent ? (node, kind == Int64(FileKind.folder.rawValue), size) : nil
    }

    /// Finds something in the backup, also when it has been deleted since. Works without the share.
    public func entry(for path: String) -> (path: String, isFolder: Bool)? {
        guard let (node, found) = try? find(Disk.settle(path)), found != "/",
            let kinds = try? catalog.db.query("SELECT kind FROM versions WHERE node=? ORDER BY id DESC LIMIT 1", [.int(node)], { $0.int(0) }) else { return nil }
        // Without a version it is a folder that a source is in.
        return (found, kinds.first.map { $0 == Int64(FileKind.folder.rawValue) } ?? true)
    }
}
