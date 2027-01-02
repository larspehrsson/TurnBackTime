import Foundation

public struct ListItem {
    public var name: String
    public var isFolder: Bool
    public var isDeleted: Bool
    public var size: Int64
    public var modified: Date
    public var versions: Int
}

public struct VersionInfo: Identifiable {
    public var id: Int64
    /// When this version was first backed up.
    public var backedUp: Date
    public var modified: Date
    public var size: Int64
    public var isCurrent: Bool
    /// When a backup first found it replaced or deleted.
    public var ended: Date?
    /// Can be restored without the drive.
    public var isOnThisMac = false
}

extension Repository {
    static func date(_ ns: Int64) -> Date { Date(timeIntervalSince1970: Double(ns) / 1e9) }

    /// Finds a path as the user typed it, also when it goes through a link such as /tmp.
    func find(_ path: String) throws -> (node: Int64, path: String) {
        var candidates = [path]
        let parent = (path as NSString).deletingLastPathComponent
        if let real = Disk.resolve(parent) { candidates.append(Disk.join(real, (path as NSString).lastPathComponent)) }
        guard let root = try shown()?.root else { throw try noPlace() ?? BackupError("\(path) isn't in this backup") }
        for c in candidates { if let node = try catalog.node(at: c, root: root) { return (node, c) } }
        throw BackupError("\(path) isn't in this backup")
    }

    /// What a folder contains or used to contain.
    public func list(_ path: String) throws -> [ListItem] {
        let (node, _) = try find(path)
        return try catalog.db.query("""
            SELECT n.name, v.kind, v.size, v.modified, v.ended_run,
                (SELECT count(*) FROM versions x WHERE x.node=n.id AND x.kind<>2)
            FROM nodes n LEFT JOIN versions v ON v.id=(SELECT max(id) FROM versions WHERE node=n.id)
            WHERE n.parent=?
            """, [.int(node)]) {
            // No version of its own: a folder above the sources.
            ListItem(name: $0.text(0), isFolder: $0.isNull(1) || $0.int(1) == 2, isDeleted: !$0.isNull(4),
                     size: $0.int(2), modified: Self.date($0.int(3)), versions: Int($0.int(5)))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// All stored versions of a file, newest first.
    public func versions(of path: String) throws -> [VersionInfo] {
        let (node, _) = try find(path)
        var result = try catalog.db.query("""
            SELECT v.id, r.finished, v.modified, v.size, v.ended_run, e.finished FROM versions v
            LEFT JOIN runs r ON r.id=v.created_run LEFT JOIN runs e ON e.id=v.ended_run
            WHERE v.node=? AND v.kind<>2 ORDER BY v.id DESC
            """, [.int(node)]) {
            VersionInfo(id: $0.int(0), backedUp: Date(timeIntervalSince1970: $0.double(1)), modified: Self.date($0.int(2)),
                        size: $0.int(3), isCurrent: $0.isNull(4),
                        ended: $0.isNull(5) ? nil : Date(timeIntervalSince1970: $0.double(5)))
        }
        guard try catalog.base() != nil else { return result }
        let reader = self.reader
        let here = Set(try catalog.versions(where: "node=? AND kind<>2", [.int(node)]).filter { try isOnThisMac($0, reader) }.map(\.id))
        for i in result.indices { result[i].isOnThisMac = here.contains(result[i].id) }
        return result
    }

    public struct Summary {
        public var files: Int64
        public var bytes: Int64
        public var versions: Int64
        /// By all computers together, since they can share contents.
        public var stored: Int64
        public var lastRun: RunInfo?
        public var lastCompleteRun: RunInfo?
        /// What is only on this Mac until the drive is back, and since when.
        public var waiting: Int64
        public var waitingSince: Date?
    }

    public func summary() throws -> Summary {
        putBackAfterCrash()
        let db = catalog.db, id = SQLValue.int(try shown()?.id ?? 0)
        let mine = "FROM versions v JOIN runs r ON r.id=v.created_run WHERE r.computer=?"
        return Summary(files: try db.number("SELECT count(*) \(mine) AND ended_run IS NULL AND kind<>2", [id]) ?? 0,
                       bytes: try db.number("SELECT sum(size) \(mine) AND ended_run IS NULL AND kind=1", [id]) ?? 0,
                       versions: try db.number("SELECT count(*) \(mine) AND kind<>2", [id]) ?? 0,
                       stored: try db.number("SELECT sum(stored) FROM objects") ?? 0,
                       lastRun: try catalog.runs(where: "computer=?", [id]).last,
                       lastCompleteRun: try catalog.runs(where: "computer=? AND complete=1", [id]).last,
                       waiting: try waitingBytes(), waitingSince: try waitingSince())
    }

    /// What every computer has in the backup.
    public struct Usage {
        public struct Part {
            /// Now, without deleted files and old versions.
            public var files: Int64 = 0
            public var bytes: Int64 = 0
            public var versions: Int64 = 0
            /// The space for contents that no other computer has, also of old versions.
            public var stored: Int64 = 0
        }
        public var mine = Part()
        /// By the number of the computer.
        public var others: [Int64: Part] = [:]
        /// The space for contents that several computers have. Those are stored once.
        public var shared: Int64 = 0

        public var total: Part {
            others.values.reduce(mine) { .init(files: $0.files + $1.files, bytes: $0.bytes + $1.bytes, versions: $0.versions + $1.versions, stored: $0.stored + $1.stored) }
        }
    }

    /// Goes through the whole catalog, which takes a second with a million versions.
    public func usage() throws -> Usage {
        var parts: [Int64: Usage.Part] = [:], usage = Usage()
        for (id, versions, files, bytes) in try catalog.db.query("""
            SELECT r.computer, count(*), sum(v.ended_run IS NULL), sum(CASE WHEN v.ended_run IS NULL AND v.kind=1 THEN v.size ELSE 0 END)
            FROM versions v JOIN runs r ON r.id=v.created_run WHERE v.kind<>2 GROUP BY r.computer
            """, [], { ($0.int(0), $0.int(1), $0.int(2), $0.int(3)) }) { parts[id] = .init(files: files, bytes: bytes, versions: versions) }
        for (id, stored) in try catalog.db.query("""
            WITH used AS (
                SELECT c.object, r.computer FROM chunks c JOIN versions v ON v.id=c.version JOIN runs r ON r.id=v.created_run
                UNION ALL SELECT v.metadata, r.computer FROM versions v JOIN runs r ON r.id=v.created_run WHERE v.metadata IS NOT NULL),
            users AS (SELECT object, min(computer) AS first, max(computer) AS last FROM used GROUP BY object)
            SELECT CASE WHEN first=last THEN first END AS only, sum(o.stored) FROM users JOIN objects o ON o.id=object GROUP BY only
            """, [], { ($0.optionalInt(0), $0.int(1)) }) {
            if let id { parts[id, default: .init()].stored = stored } else { usage.shared = stored }
        }
        if let me = try currentPlace()?.id { usage.mine = parts.removeValue(forKey: me) ?? .init() }
        for c in try others() where parts[c.id] == nil { parts[c.id] = .init() }  // it has no files yet
        usage.others = parts
        return usage
    }
}

// MARK: For browsing as a tree

/// Which state of the files to show.
public enum Moment: Hashable {
    /// The newest state, together with everything deleted that can still be restored.
    case everything
    case run(Int64)
}

public struct BrowseItem {
    public var node: Int64
    public var name: String
    public var isFolder: Bool
    public var isLink: Bool
    public var isDeleted: Bool
    public var size: Int64
    /// Nil for folders above the sources, which aren't backed up themselves.
    public var modified: Date?
    public var versions: Int
    /// When a backup first found that it was gone. Nil when it isn't deleted.
    public var deleted: Date?
}

extension Repository {
    private static let browseColumns = """
        SELECT n.id, n.name, v.kind, v.size, v.modified, v.ended_run,
            (SELECT count(*) FROM versions x WHERE x.node=n.id AND x.kind<>2), (SELECT finished FROM runs WHERE id=v.ended_run)
        FROM nodes n
        """

    /// Folders above the sources have no versions, and are always shown.
    private static func join(_ moment: Moment) -> (String, [SQLValue]) {
        switch moment {
        case .everything:
            return (" LEFT JOIN versions v ON v.id=(SELECT max(id) FROM versions WHERE node=n.id) WHERE 1", [])
        case .run(let id):
            return ("""
                 LEFT JOIN versions v ON v.id=(SELECT max(id) FROM versions WHERE node=n.id AND created_run<=?1
                    AND (ended_run IS NULL OR ended_run>?1))
                WHERE (v.id IS NOT NULL OR NOT EXISTS (SELECT 1 FROM versions WHERE node=n.id))
                """, [.int(id)])
        }
    }

    private static func item(_ r: Database.Row, _ moment: Moment) -> BrowseItem {
        BrowseItem(node: r.int(0), name: r.text(1), isFolder: r.isNull(2) || r.int(2) == 2, isLink: r.int(2) == 3,
                   isDeleted: moment == .everything && !r.isNull(5), size: r.int(3), modified: r.optionalInt(4).map(date),
                   versions: Int(r.int(6)), deleted: moment == .everything && !r.isNull(7) ? Date(timeIntervalSince1970: r.double(7)) : nil)
    }

    /// What is in a folder. Nil is the top.
    public func children(of node: Int64?, at moment: Moment) throws -> [BrowseItem] {
        let (join, values) = Self.join(moment)
        guard let node = try node ?? shown()?.root else { return [] }
        return try catalog.db.query("\(Self.browseColumns)\(join) AND n.parent=?\(values.count + 1)", values + [.int(node)]) { Self.item($0, moment) }
    }

    /// How much is in every folder, by its node: what recovering that folder brings back. So deleted
    /// files don't count, except in a deleted folder, which has what was in it when it was deleted.
    /// A folder without files isn't in here. All at once, because the ones at the top need nearly
    /// everything anyway.
    public func folderSizes(at moment: Moment) throws -> [Int64: Int64] {
        struct Folder { var parent: Int64, ended: Int64?, bytes: Int64 = 0 }
        var folders: [Int64: Folder] = [:]
        for (id, parent, ended) in try catalog.db.query("""
            SELECT n.id, n.parent, (SELECT ended_run FROM versions WHERE node=n.id ORDER BY id DESC LIMIT 1)
            FROM nodes n WHERE n.id IN (SELECT parent FROM nodes)
            """, [], { ($0.int(0), $0.int(1), $0.optionalInt(2)) }) { folders[id] = Folder(parent: parent, ended: ended) }

        let files: [(parent: Int64, ended: Int64?, bytes: Int64)]
        switch moment {
        case .everything:
            files = try catalog.db.query("""
                SELECT n.parent, v.ended_run, sum(v.size) FROM nodes n JOIN versions v ON v.id=(SELECT max(id) FROM versions WHERE node=n.id)
                WHERE v.kind=1 GROUP BY n.parent, v.ended_run
                """) { ($0.int(0), $0.optionalInt(1), $0.int(2)) }
        case .run(let id):
            files = try catalog.db.query("""
                SELECT n.parent, NULL, sum(v.size) FROM versions v JOIN nodes n ON n.id=v.node
                WHERE v.kind=1 AND v.created_run<=?1 AND (v.ended_run IS NULL OR v.ended_run>?1) GROUP BY n.parent
                """, [.int(id)]) { ($0.int(0), nil, $0.int(2)) }
        }
        for file in files {
            var id = file.parent
            // A deleted file counts as far up as the folders that were deleted together with it.
            while let folder = folders[id], file.ended == nil || folder.ended == file.ended {
                folders[id]!.bytes += file.bytes
                if folder.parent == id { break }
                id = folder.parent
            }
        }
        return folders.compactMapValues { $0.bytes > 0 ? $0.bytes : nil }
    }

    /// Files and folders with this text in their name.
    public func search(_ text: String, at moment: Moment, limit: Int = 500) throws -> [(item: BrowseItem, path: String)] {
        let (join, values) = Self.join(moment)
        let pattern = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        // Folders above the sources have no version that says whose they are. With several
        // computers they are left out here.
        guard let id = try shown()?.id else { return [] }
        let alone = try catalog.computers().count < 2
        return try catalog.db.query("""
            \(Self.browseColumns)\(join) AND n.name LIKE ?\(values.count + 1) ESCAPE '\\' AND n.parent<>\(Catalog.aboveRoots)
            AND (\(alone ? "1" : "0") OR (SELECT computer FROM runs WHERE id=v.created_run)=?\(values.count + 2)) ORDER BY n.name LIMIT \(limit)
            """, values + [.text("%\(pattern)%"), .int(id)]) { Self.item($0, moment) }.map { ($0, try path(of: $0.node)) }
    }
}
