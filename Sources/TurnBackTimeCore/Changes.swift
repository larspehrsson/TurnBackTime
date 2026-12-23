import Foundation

/// What a backup did with one file.
public struct Change: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable { case new, changed, renamed, deleted }

    public var id: Int64
    /// While a backup runs, this can also be a folder that is gone with everything in it.
    public var path: String
    public var kind: Kind
    public var size: Int64?
    /// Where a renamed file was before.
    public var from: String?
}

/// What a backup did with every file.
public struct ChangeList: Sendable {
    /// The largest ones of each kind, by path.
    public var changes: [Change] = []
    /// How many there are of each kind, also those that aren't in the list.
    public var counts: [Change.Kind: Int] = [:]

    public static let limit = 5000
    public init() {}
}

extension Repository {
    /// What an earlier backup did, from what is still kept of it. At most `limit` of each kind.
    public func changes(in run: RunInfo, limit: Int = ChangeList.limit) throws -> ChangeList {
        var list = ChangeList()
        // Its number can be another one since, when it was made without the drive.
        guard let place = try catalog.computers().first(where: { $0.id == run.computer ?? 1 }),
            let id = try catalog.runs(where: "computer=?", [.int(place.id)]).last(where: { abs($0.started.timeIntervalSince(run.started)) < 0.01 })?.id else { return list }
        let other = "SELECT 1 FROM versions o WHERE o.node=v.node AND o.kind<>2 AND"
        let new = try catalog.db.query("SELECT v.node, v.size, EXISTS(\(other) o.ended_run=?1) FROM versions v WHERE v.created_run=?1 AND v.kind<>2", [.int(id)]) {
            Change(id: $0.int(0), path: "", kind: $0.int(2) == 1 ? .changed : .new, size: $0.int(1))
        }
        let gone = try catalog.db.query("SELECT v.node, v.size FROM versions v WHERE v.ended_run=?1 AND v.kind<>2 AND NOT EXISTS(\(other) o.created_run=?1)", [.int(id)]) {
            Change(id: $0.int(0), path: "", kind: .deleted, size: $0.int(1))
        }
        let old = Dictionary(uniqueKeysWithValues: try renames(in: id).map { ($0.new, $0.old) }), left = Set(old.values)
        let all = new.map { c in
            var c = c
            if old[c.id] != nil { c.kind = .renamed }
            return c
        } + gone.filter { !left.contains($0.id) }
        for (kind, all) in Dictionary(grouping: all, by: \.kind) {
            list.counts[kind] = all.count
            list.changes += all.count <= limit ? all : Array(all.sorted { $0.size! > $1.size! }.prefix(limit))
        }
        let paths = try catalog.paths(of: list.changes.map(\.id), root: place.root)
        for i in list.changes.indices { list.changes[i].path = paths[i] }
        let moved = list.changes.indices.filter { list.changes[$0].kind == .renamed }
        for (i, path) in zip(moved, try catalog.paths(of: moved.map { old[list.changes[$0].id]! }, root: place.root)) { list.changes[i].from = path }
        list.changes.sort { $0.path < $1.path }
        return list
    }

    /// Files that only got another name or place in this run, by their old and new node. In the
    /// catalog, that is one file that is gone and another one that is new. They belong together when
    /// the contents and both dates, to the nanosecond, are the same.
    func renames(in run: Int64) throws -> [(old: Int64, new: Int64)] {
        struct Same: Hashable { var kind, size, modified, born: Int64; var link: String?; var contents: [Int64] = [] }
        struct File { var version, node: Int64; var name: String; var same: Same }
        func files(_ this: String, without other: String) throws -> [File] {
            try catalog.db.query("""
                SELECT v.id, v.node, n.name, v.kind, v.size, v.modified, v.born, v.link FROM versions v JOIN nodes n ON n.id=v.node
                WHERE v.\(this)=?1 AND v.kind<>2 AND NOT EXISTS(SELECT 1 FROM versions o WHERE o.node=v.node AND o.kind<>2 AND o.\(other)=?1) ORDER BY v.node
                """, [.int(run)]) {
                File(version: $0.int(0), node: $0.int(1), name: $0.text(2),
                     same: Same(kind: $0.int(3), size: $0.int(4), modified: $0.int(5), born: $0.int(6), link: $0.optionalText(7)))
            }
        }
        func byContents(_ files: [File]) throws -> [Same: [File]] {
            Dictionary(grouping: try files.map { f in
                var f = f
                f.same.contents = try catalog.db.query("SELECT object FROM chunks WHERE version=? ORDER BY seq", [.int(f.version)]) { $0.int(0) }
                return f
            }, by: \.same)
        }
        // The contents only of those that can be one: a first backup of a large folder has very many.
        var gone = try files("ended_run", without: "created_run")
        guard !gone.isEmpty else { return [] }
        let before = Set(gone.map(\.same)), new = try files("created_run", without: "ended_run").filter { before.contains($0.same) }
        let after = Set(new.map(\.same))
        gone.removeAll { !after.contains($0.same) }

        let old = try byContents(gone)
        var result: [(old: Int64, new: Int64)] = []
        for (same, new) in try byContents(new) {
            // Of several copies, those with the same name first: then their folder was moved.
            var names = Dictionary(grouping: (old[same] ?? []).reversed(), by: \.name), rest: [Int64] = []
            for f in new {
                if let match = names[f.name]?.popLast() { result.append((match.node, f.node)) } else { rest.append(f.node) }
            }
            result += zip(names.values.joined().map(\.node).sorted(), rest).map { ($0, $1) }
        }
        return result
    }
}
