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
        let patterns = ExcludePatterns(exclude)
        var here = source, relative = ""
        for name in path.dropFirst(source.count).split(separator: "/").map(String.init) {
            let parent = here
            here = Disk.join(here, name)
            relative = relative.isEmpty ? name : relative + "/" + name
            var s = stat()
            let isFolder = here != path || lstat(here, &s) == 0 && s.kind == S_IFDIR
            if excludedPaths.contains(here) { return .leftOut("“\(name)” is unticked in the folders of this backup") }
            if patterns.excludes(relative, isFolder: isFolder) { return .leftOut("“\(name)” matches one of the exclusions") }
            if isFolder && skipRegenerable && Regenerable.matches(name, at: here, siblings: Set((try? Disk.list(parent)) ?? [])) {
                return .leftOut("“\(name)” is a folder that can be recreated")
            }
        }
        return .included
    }
}

extension Repository {
    /// Finds something in the backup, also when it has been deleted since. Works without the share.
    public func entry(for path: String) -> (path: String, isFolder: Bool)? {
        guard let (node, found) = try? find(Disk.settle(path)), found != "/",
            let kinds = try? catalog.db.query("SELECT kind FROM versions WHERE node=? ORDER BY id DESC LIMIT 1", [.int(node)], { $0.int(0) }) else { return nil }
        // Without a version it is a folder that a source is in.
        return (found, kinds.first.map { $0 == Int64(FileKind.folder.rawValue) } ?? true)
    }
}
