import Foundation

/// The database on this Mac: every file, every version, and where each piece is stored.
///
/// Changes made through the "add/end/replace" methods are also passed to `journal`, which
/// writes them to the data files, so the catalog can always be rebuilt from the share.
final class Catalog {
    let db: Database
    var journal: ((Entry) throws -> Void)?

    static let schemaVersion: Int64 = 2

    init(path: String) throws {
        db = try Database(path: path)
        try db.script("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-65536;")
        let version = try db.number("PRAGMA user_version") ?? 0
        guard version <= Self.schemaVersion else { throw BackupError("\(path) was made by a newer version of TurnBackTime") }
        if version == 0 {
            try db.script("""
                BEGIN;
                CREATE TABLE meta(key TEXT PRIMARY KEY, value) WITHOUT ROWID;
                CREATE TABLE runs(id INTEGER PRIMARY KEY, started REAL NOT NULL, finished REAL NOT NULL,
                    complete INTEGER NOT NULL, new_files INTEGER NOT NULL, changed_files INTEGER NOT NULL,
                    removed_files INTEGER NOT NULL, bytes_read INTEGER NOT NULL, bytes_stored INTEGER NOT NULL,
                    total_files INTEGER NOT NULL, total_bytes INTEGER NOT NULL, computer INTEGER NOT NULL DEFAULT 1);
                CREATE TABLE computers(id INTEGER PRIMARY KEY, machine TEXT NOT NULL, name TEXT NOT NULL,
                    root INTEGER NOT NULL, config BLOB NOT NULL);
                CREATE TABLE nodes(id INTEGER PRIMARY KEY, parent INTEGER NOT NULL, name TEXT NOT NULL);
                CREATE UNIQUE INDEX nodes_by_name ON nodes(parent, name);
                CREATE TABLE versions(id INTEGER PRIMARY KEY, node INTEGER NOT NULL, created_run INTEGER NOT NULL,
                    ended_run INTEGER, kind INTEGER NOT NULL, size INTEGER NOT NULL, modified INTEGER NOT NULL,
                    changed INTEGER NOT NULL, born INTEGER NOT NULL, mode INTEGER NOT NULL, uid INTEGER NOT NULL,
                    gid INTEGER NOT NULL, flags INTEGER NOT NULL, link TEXT, metadata INTEGER);
                CREATE INDEX versions_by_node ON versions(node);
                CREATE UNIQUE INDEX current_version ON versions(node) WHERE ended_run IS NULL;
                CREATE TABLE chunks(version INTEGER NOT NULL, seq INTEGER NOT NULL, object INTEGER NOT NULL,
                    PRIMARY KEY(version, seq)) WITHOUT ROWID;
                CREATE TABLE objects(id INTEGER PRIMARY KEY, hash BLOB NOT NULL, file INTEGER NOT NULL,
                    offset INTEGER NOT NULL, stored INTEGER NOT NULL, raw INTEGER NOT NULL);
                CREATE UNIQUE INDEX objects_by_hash ON objects(hash);
                PRAGMA user_version=\(Self.schemaVersion);
                COMMIT;
                """)
        } else if version == 1 {
            try db.script("""
                BEGIN;
                ALTER TABLE runs ADD COLUMN computer INTEGER NOT NULL DEFAULT 1;
                CREATE TABLE computers(id INTEGER PRIMARY KEY, machine TEXT NOT NULL, name TEXT NOT NULL,
                    root INTEGER NOT NULL, config BLOB NOT NULL);
                PRAGMA user_version=2;
                COMMIT;
                """)
        }
    }

    // MARK: Computers

    func computers() throws -> [Computer] {
        try db.query("SELECT id,machine,name,root,config FROM computers ORDER BY id") {
            Computer(id: $0.int(0), machine: $0.text(1), name: $0.text(2), root: $0.int(3),
                     config: try JSON.decoder().decode(BackupConfig.self, from: $0.blob(4)))
        }
    }

    func put(_ c: Computer) throws {
        try db.run("INSERT OR REPLACE INTO computers VALUES(?,?,?,?,?)",
                   [.int(c.id), .text(c.machine), .text(c.name), .int(c.root), .blob(JSON.encoder().encode(c.config))])
        try journal?(Entry(computer: c))
    }

    // MARK: Position on the share

    func meta(_ key: String) throws -> Int64? {
        try db.number("SELECT value FROM meta WHERE key=?", [.text(key)])
    }

    func setMeta(_ key: String, _ value: Int64) throws {
        try db.run("INSERT OR REPLACE INTO meta VALUES(?,?)", [.text(key), .int(value)])
    }

    /// Which commit this catalog matches, and where that commit is.
    struct Head: Equatable {
        var sequence: Int64
        var commit: Location
        var end: Location
        static let empty = Head(sequence: 0, commit: Location(file: 0, offset: 0), end: Location(file: 0, offset: 0))
    }

    func head() throws -> Head {
        guard let sequence = try meta("sequence"), let file = try meta("file"),
            let offset = try meta("commit"), let end = try meta("end") else { return .empty }
        return Head(sequence: sequence, commit: Location(file: Int(file), offset: offset),
                    end: Location(file: Int(file), offset: end))
    }

    func setHead(_ h: Head) throws {
        try setMeta("sequence", h.sequence)
        try setMeta("file", Int64(h.end.file))
        try setMeta("commit", h.commit.offset)
        try setMeta("end", h.end.offset)
    }

    /// What is in the commit that this catalog matches. Nil when that isn't known. An older version
    /// changes the head and leaves this as it was, so it says which commit it is about.
    func headHash() throws -> String? {
        guard let text = try db.query("SELECT value FROM meta WHERE key='commit_hash'", [], { $0.text(0) }).first else { return nil }
        let about = Self.name(try head())
        return text.hasPrefix(about) ? String(text.dropFirst(about.count)) : nil
    }

    func setHead(_ h: Head, hash: String?) throws {
        try setHead(h)
        if let hash { try db.run("INSERT OR REPLACE INTO meta VALUES('commit_hash',?)", [.text(Self.name(h) + hash)]) }
    }

    private static func name(_ h: Head) -> String { "\(h.sequence):\(h.commit.file):\(h.commit.offset):" }

    /// While new data waits on this Mac: the last commit that is on the share. Nil when the
    /// share has everything.
    func base() throws -> Head? {
        guard let sequence = try meta("share_sequence"), let file = try meta("share_file"),
            let offset = try meta("share_commit"), let end = try meta("share_end") else { return nil }
        return Head(sequence: sequence, commit: Location(file: Int(file), offset: offset),
                    end: Location(file: Int(file), offset: end))
    }

    func setBase(_ h: Head) throws {
        try setMeta("share_sequence", h.sequence)
        try setMeta("share_file", Int64(h.end.file))
        try setMeta("share_commit", h.commit.offset)
        try setMeta("share_end", h.end.offset)
        // Stays the same while waiting data is copied, because a run can be in several commits.
        if try meta("share_run") == nil { try setMeta("share_run", try db.number("SELECT max(id) FROM runs") ?? 0) }
    }

    func clearBase() throws { try db.run("DELETE FROM meta WHERE key LIKE 'share@_%' ESCAPE '@'") }

    // MARK: Files and folders

    struct Child {
        var node: Int64
        var name: String
        var version: Int64?
        var kind: FileKind?
        var size: Int64
        var modified: Int64
        var changed: Int64
        var mode: Int64
    }

    func children(of node: Int64) throws -> [Child] {
        try db.query("""
            SELECT n.id, n.name, v.id, v.kind, v.size, v.modified, v.changed, v.mode FROM nodes n
            LEFT JOIN versions v ON v.node=n.id AND v.ended_run IS NULL WHERE n.parent=?
            """, [.int(node)]) {
            Child(node: $0.int(0), name: $0.text(1), version: $0.optionalInt(2),
                  kind: $0.optionalInt(3).flatMap { FileKind(rawValue: Int($0)) },
                  size: $0.int(4), modified: $0.int(5), changed: $0.int(6), mode: $0.int(7))
        }
    }

    func child(of parent: Int64, named name: String) throws -> Int64? {
        if let exact = try db.number("SELECT id FROM nodes WHERE parent=? AND name=?", [.int(parent), .text(name)]) {
            return exact
        }
        // The same name can be typed and stored with different Unicode forms of é, ø and so on.
        guard name.utf8.contains(where: { $0 > 127 }) else { return nil }
        return try db.query("SELECT id, name FROM nodes WHERE parent=?", [.int(parent)]) { ($0.int(0), $0.text(1)) }
            .first { $0.1 == name }?.0
    }

    /// The root folder of the first computer is node 0 and has no row of its own. The others
    /// have a row with this parent.
    static let aboveRoots: Int64 = -1

    func node(at path: String, root: Int64) throws -> Int64? {
        var node = root
        for part in path.split(separator: "/") {
            guard let next = try child(of: node, named: String(part)) else { return nil }
            node = next
        }
        return node
    }

    /// Every symbolic link that is in the backup now, and what it says.
    func currentLinks(of computer: Computer) throws -> [(path: String, text: String)] {
        let rows = try db.query("""
            SELECT v.node, v.link FROM versions v JOIN runs r ON r.id=v.created_run
            WHERE v.ended_run IS NULL AND v.kind=\(FileKind.symlink.rawValue) AND r.computer=?
            """, [.int(computer.id)]) { ($0.int(0), $0.text(1)) }
        return Array(zip(try paths(of: rows.map(\.0), root: computer.root), rows.map(\.1)))
    }

    /// Where files and folders are, on the computer with this root.
    func paths(of nodes: [Int64], root: Int64) throws -> [String] {
        var folders: [Int64: String] = [root: ""]
        func path(_ node: Int64) throws -> String {
            if let known = folders[node] { return known }
            guard let (parent, name) = try db.query("SELECT parent, name FROM nodes WHERE id=?", [.int(node)], { ($0.int(0), $0.text(1)) }).first else {
                throw BackupError("The catalog is damaged: item \(node) is missing. Run \"rebuild\"")
            }
            let result = try path(parent) + "/" + name
            folders[node] = result
            return result
        }
        return try nodes.map(path)
    }

    func addNode(parent: Int64, name: String) throws -> Int64 {
        try db.run("INSERT INTO nodes(parent, name) VALUES(?,?)", [.int(parent), .text(name)])
        let id = db.lastID
        try journal?(Entry(node: .init(id: id, parent: parent, name: name)))
        return id
    }

    // MARK: Versions

    static let versionColumns = "id,node,created_run,ended_run,kind,size,modified,changed,born,mode,uid,gid,flags,link,metadata"

    static func version(_ r: Database.Row) -> VersionRow {
        VersionRow(id: r.int(0), node: r.int(1), createdRun: r.int(2), endedRun: r.optionalInt(3),
                   kind: FileKind(rawValue: Int(r.int(4))) ?? .file, size: r.int(5), modified: r.int(6),
                   changed: r.int(7), born: r.int(8), mode: r.int(9), uid: r.int(10), gid: r.int(11),
                   flags: r.int(12), link: r.optionalText(13), metadata: r.optionalInt(14))
    }

    func versions(where condition: String, _ values: [SQLValue]) throws -> [VersionRow] {
        var rows = try db.query("SELECT \(Self.versionColumns) FROM versions WHERE \(condition)", values, Self.version)
        for i in rows.indices where rows[i].kind == .file { rows[i].chunks = try chunks(of: rows[i].id) }
        return rows
    }

    func chunks(of version: Int64) throws -> [Int64] {
        try db.query("SELECT object FROM chunks WHERE version=? ORDER BY seq", [.int(version)]) { $0.int(0) }
    }

    /// Adds a version, or replaces the one with the same id. An id of 0 means "pick one".
    @discardableResult
    func put(_ version: VersionRow) throws -> Int64 {
        var v = version
        // After something that wasn't finished, not a number that the share can have used.
        if v.id == 0, let last = try meta("share_version") { v.id = max(last, try db.number("SELECT max(id) FROM versions") ?? 0) + 1 }
        try db.run("INSERT OR REPLACE INTO versions(\(Self.versionColumns)) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", [
            v.id == 0 ? .null : .int(v.id), .int(v.node), .int(v.createdRun), .optional(v.endedRun),
            .int(Int64(v.kind.rawValue)), .int(v.size), .int(v.modified), .int(v.changed), .int(v.born),
            .int(v.mode), .int(v.uid), .int(v.gid), .int(v.flags), .optional(v.link), .optional(v.metadata),
        ])
        if v.id == 0 { v.id = db.lastID } else { try db.run("DELETE FROM chunks WHERE version=?", [.int(v.id)]) }
        for (i, object) in v.chunks.enumerated() {
            try db.run("INSERT INTO chunks VALUES(?,?,?)", [.int(v.id), .int(Int64(i)), .int(object)])
        }
        try journal?(Entry(version: v))
        return v.id
    }

    func end(version: Int64, run: Int64) throws {
        try db.run("UPDATE versions SET ended_run=? WHERE id=?", [.int(run), .int(version)])
        try journal?(Entry(end: .init(version: version, run: run)))
    }

    /// Current versions of a node and everything below it.
    func currentVersions(under node: Int64) throws -> [(id: Int64, kind: FileKind)] {
        try db.query("""
            WITH RECURSIVE tree(id) AS (SELECT ? UNION ALL SELECT n.id FROM nodes n JOIN tree t ON n.parent=t.id)
            SELECT v.id, v.kind FROM tree t JOIN versions v ON v.node=t.id AND v.ended_run IS NULL
            """, [.int(node)]) { ($0.int(0), FileKind(rawValue: Int($0.int(1))) ?? .file) }
    }

    // MARK: Stored objects

    struct Object {
        var id: Int64
        var hash: Data
        var location: Location
        var stored: Int64
        var raw: Int64
    }

    static func object(_ r: Database.Row) -> Object {
        Object(id: r.int(0), hash: r.blob(1), location: Location(file: Int(r.int(2)), offset: r.int(3)),
               stored: r.int(4), raw: r.int(5))
    }

    func object(ifThere id: Int64) throws -> Object? {
        try db.query("SELECT id,hash,file,offset,stored,raw FROM objects WHERE id=?", [.int(id)], Self.object).first
    }

    func object(_ id: Int64) throws -> Object {
        guard let o = try object(ifThere: id) else { throw BackupError("The catalog refers to data it has no record of (object \(id))") }
        return o
    }

    func objectID(hash: Data) throws -> Int64? {
        try db.number("SELECT id FROM objects WHERE hash=?", [.blob(hash)])
    }

    func addObject(hash: Data, at location: Location, stored: Int64, raw: Int64) throws -> Int64 {
        try db.run("INSERT INTO objects(hash,file,offset,stored,raw) VALUES(?,?,?,?,?)",
                   [.blob(hash), .int(Int64(location.file)), .int(location.offset), .int(stored), .int(raw)])
        let id = db.lastID
        try journal?(Entry(object: .init(id: id, hash: hash.hex, file: location.file, offset: location.offset,
                                         stored: stored, raw: raw)))
        return id
    }

    /// The same contents, but stored in another place. In a list, this takes the place of what
    /// earlier lists say about the object.
    func moveObject(_ o: Object, to location: Location, stored: Int64) throws {
        try db.run("UPDATE objects SET file=?, offset=?, stored=? WHERE id=?",
                   [.int(Int64(location.file)), .int(location.offset), .int(stored), .int(o.id)])
        try journal?(Entry(object: .init(id: o.id, hash: o.hash.hex, file: location.file, offset: location.offset,
                                         stored: stored, raw: o.raw)))
    }

    // MARK: Runs

    func put(_ r: RunInfo) throws {
        try db.run("INSERT OR REPLACE INTO runs VALUES(?,?,?,?,?,?,?,?,?,?,?,?)", [
            .int(r.id), .text(String(r.started.timeIntervalSince1970)), .text(String(r.finished.timeIntervalSince1970)),
            .int(r.complete ? 1 : 0), .int(r.newFiles), .int(r.changedFiles), .int(r.removedFiles), .int(r.bytesRead), .int(r.bytesStored),
            .int(r.totalFiles), .int(r.totalBytes), .int(r.computer ?? 1),
        ])
    }

    func runs(where condition: String = "1", _ values: [SQLValue] = []) throws -> [RunInfo] {
        try db.query("""
            SELECT id,started,finished,complete,new_files,changed_files,removed_files,bytes_read,bytes_stored,
                total_files,total_bytes,computer FROM runs WHERE \(condition) ORDER BY id
            """, values) {
            RunInfo(id: $0.int(0), started: Date(timeIntervalSince1970: $0.double(1)),
                    finished: Date(timeIntervalSince1970: $0.double(2)), complete: $0.int(3) == 1,
                    newFiles: $0.int(4), changedFiles: $0.int(5), removedFiles: $0.int(6), bytesRead: $0.int(7),
                    bytesStored: $0.int(8), totalFiles: $0.int(9), totalBytes: $0.int(10), computer: $0.int(11))
        }
    }

    // MARK: Rebuilding

    func clear() throws {
        for table in ["computers", "runs", "nodes", "versions", "chunks", "objects", "meta"] { try db.run("DELETE FROM \(table)") }
    }

    /// Replays one line of a list from the share.
    /// Anything else could lead out of the folder that something is restored to.
    static func isName(_ name: String) -> Bool { !["", ".", ".."].contains(name) && !name.utf8.contains { $0 == UInt8(ascii: "/") || $0 == 0 } }

    func apply(_ e: Entry) throws {
        if let n = e.node {
            guard Self.isName(n.name) else { throw BackupError("Damaged list: “\(n.name)” can't be the name of a file") }
            // A folder is always there before what is in it. So nothing can be inside itself, and every way up ends.
            guard n.id > 0, n.parent < n.id else { throw BackupError("Damaged list: item \(n.id) can't be in \(n.parent)") }
            try db.run("INSERT OR REPLACE INTO nodes VALUES(?,?,?)", [.int(n.id), .int(n.parent), .text(n.name)])
        }
        if let o = e.object {
            guard let hash = Data(hex: o.hash) else { throw BackupError("Damaged list: bad hash") }
            try db.run("INSERT OR REPLACE INTO objects VALUES(?,?,?,?,?,?)", [
                .int(o.id), .blob(hash), .int(Int64(o.file)), .int(o.offset), .int(o.stored), .int(o.raw),
            ])
        }
        if let v = e.version { try put(v) }
        if let x = e.end { try end(version: x.version, run: x.run) }
        if let r = e.run { try put(r) }
        if let c = e.computer { try put(c) }
    }

    /// The whole catalog as entries, for a list that doesn't depend on earlier ones.
    func forEachEntry(_ body: (Entry) throws -> Void) throws {
        for c in try computers() { try body(Entry(computer: c)) }
        for r in try runs() { try body(Entry(run: r)) }
        try db.query("SELECT id,parent,name FROM nodes ORDER BY id") {
            try body(Entry(node: .init(id: $0.int(0), parent: $0.int(1), name: $0.text(2))))
        }
        try db.query("SELECT id,hash,file,offset,stored,raw FROM objects ORDER BY id") {
            let o = Self.object($0)
            try body(Entry(object: .init(id: o.id, hash: o.hash.hex, file: o.location.file, offset: o.location.offset,
                                         stored: o.stored, raw: o.raw)))
        }
        try db.query("SELECT \(Self.versionColumns) FROM versions ORDER BY id") {
            var v = Self.version($0)
            if v.kind == .file { v.chunks = try chunks(of: v.id) }
            try body(Entry(version: v))
        }
    }
}
