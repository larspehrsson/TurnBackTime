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
        let added = Set(paths)
        new.excludedPaths = added.union(excludedPaths).filter { !Backup.isInside(($0 as NSString).deletingLastPathComponent, added) }.sorted()
        return new
    }

    /// Whether this file or folder is inside a source, and not left out already.
    public func canLeaveOut(_ path: String, isFolder: Bool) -> Bool { !excludable([(path, isFolder)]).isEmpty }

    /// Those that are inside a source, and not left out already.
    public func excludable(_ items: [(path: String, isFolder: Bool)]) -> [String] {
        let patterns = ExcludePatterns(exclude), unticked = Set(excludedPaths)
        return items.filter { i in place(of: i.path).map { !leavesOut($0.parts, of: $0.source, isFolder: i.isFolder, patterns, unticked) } ?? false }.map(\.path)
    }

    /// The folders that all of these are in and that can be excluded, the nearest first.
    public func excludableFolders(around paths: [String]) -> [String] {
        guard var folder = paths.first else { return [] }
        var found: [String] = []
        while folder != "/", !folder.isEmpty {
            folder = (folder as NSString).deletingLastPathComponent
            if paths.allSatisfy({ $0.hasPrefix(folder + "/") }), canLeaveOut(folder, isFolder: true) { found.append(folder) }
        }
        return found
    }

    /// Which of these the next backup leaves out, because of an exclusion or because they are unticked.
    public func leftOut(of items: [(path: String, isFolder: Bool)]) -> Set<String> {
        let patterns = ExcludePatterns(exclude), unticked = Set(excludedPaths)
        return Set(items.filter { i in place(of: i.path).map { leavesOut($0.parts, of: $0.source, isFolder: i.isFolder, patterns, unticked) } ?? false }.map(\.path))
    }

    public func leftOut(of failures: [Failure]) -> Set<Failure.ID> { leftOut(of: failures.map { ($0.path, $0.isFolder) }) }

    /// The source that this is in, and the names from there. Nil for a source itself.
    private func place(of path: String) -> (source: String, parts: [String])? {
        guard let source = sources.first(where: { $0 == "/" ? path != "/" : path.hasPrefix($0 + "/") }) else { return nil }
        let parts = path.dropFirst(source == "/" ? 0 : source.count).split(separator: "/").map(String.init)
        return parts.isEmpty ? nil : (source, parts)
    }

    private func leavesOut(_ parts: [String], of source: String, isFolder: Bool, _ patterns: ExcludePatterns, _ unticked: Set<String>) -> Bool {
        var here = source, rel = ""
        for (i, part) in parts.enumerated() {
            here = Disk.join(here, part)
            rel = rel.isEmpty ? part : rel + "/" + part
            if unticked.contains(here) || patterns.excludes(rel, isFolder: i < parts.count - 1 || isFolder) { return true }
        }
        return false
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
