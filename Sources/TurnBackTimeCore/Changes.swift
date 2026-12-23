import Foundation

/// What a backup did with one file.
public struct Change: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable { case new, changed, deleted }

    public var id: Int64
    /// While a backup runs, this can also be a folder that is gone with everything in it.
    public var path: String
    public var kind: Kind
    public var size: Int64?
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
        for (kind, all) in Dictionary(grouping: new + gone, by: \.kind) {
            list.counts[kind] = all.count
            list.changes += all.count <= limit ? all : Array(all.sorted { $0.size! > $1.size! }.prefix(limit))
        }
        let paths = try catalog.paths(of: list.changes.map(\.id), root: place.root)
        for i in list.changes.indices { list.changes[i].path = paths[i] }
        list.changes.sort { $0.path < $1.path }
        return list
    }
}
