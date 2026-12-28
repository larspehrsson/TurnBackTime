import Foundation

/// Which folders are ticked. A ticked folder includes everything in it, also what is added
/// later, except for what has been unticked.
public struct FolderSelection: Equatable {
    public enum State { case on, off, mixed }

    public private(set) var included: Set<String>
    public private(set) var excluded: Set<String>

    public init(included: [String] = [], excluded: [String] = []) {
        self.included = Set(included)
        self.excluded = Set(excluded)
    }

    private static func parent(_ path: String) -> String? { path == "/" ? nil : (path as NSString).deletingLastPathComponent }
    private static func isBelow(_ path: String, _ folder: String) -> Bool { path != folder && path.hasPrefix(folder == "/" ? "/" : folder + "/") }

    private func isOn(_ path: String) -> Bool {
        var next: String? = path
        while let p = next {
            if excluded.contains(p) { return false }
            if included.contains(p) { return true }
            next = Self.parent(p)
        }
        return false
    }

    public func state(of path: String) -> State {
        let below = { Self.isBelow($0, path) }
        if isOn(path) { return excluded.contains(where: below) ? .mixed : .on }
        return included.contains(where: below) ? .mixed : .off
    }

    /// Undoes that this was unticked, and nothing else.
    public mutating func stopLeavingOut(_ path: String) { excluded.remove(path) }

    /// `contents` lists what is in a folder. It is needed to tick something inside an unticked
    /// folder: that folder gets ticked, and everything else in it unticked.
    public mutating func toggle(_ path: String, contents: (String) -> [String]) {
        let turnOn = state(of: path) != .on
        included = included.filter { $0 != path && !Self.isBelow($0, path) }
        excluded = excluded.filter { $0 != path && !Self.isBelow($0, path) }
        guard isOn(path) != turnOn else { return }
        if !turnOn { excluded.insert(path); return }

        // Is it inside something unticked, that is itself inside something ticked?
        var blocked: String?
        var next = Self.parent(path)
        while let p = next { if excluded.contains(p) { blocked = p; break }; next = Self.parent(p) }
        guard let blocked else { included.insert(path); return }
        excluded.remove(blocked)
        var folder = path
        while folder != blocked, let parent = Self.parent(folder) {
            for other in contents(parent) where other != folder { excluded.insert(other) }
            folder = parent
        }
    }
}
