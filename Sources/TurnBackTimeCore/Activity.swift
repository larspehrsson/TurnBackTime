import Foundation

/// One attempt at a backup, or at a cleanup.
public struct Activity: Codable {
    public var started: Date
    public var finished: Date
    public var run: RunInfo?
    public var error: String?
    public var cancelled = false
    public var warnings: [String] = []
    public var cause: Cause?
    /// Backed up to this Mac, because the drive wasn't there.
    public var offline: Bool?
    /// Files that didn't fit on this Mac and wait for the drive.
    public var waitingFiles: Int?
    /// The first of them.
    public var waitingPaths: [String]?
    /// Files that only got another name or place. `run` counts each as a new and a deleted one.
    public var renamedFiles: Int?
    /// Only there when it was a cleanup.
    public var cleanup: Cleanup?

    public struct Cleanup: Codable, Equatable {
        public var versions: Int64 = 0
        public var freed: Int64 = 0
        public init(versions: Int64 = 0, freed: Int64 = 0) { (self.versions, self.freed) = (versions, freed) }
    }

    public enum Cause: String, Codable {
        /// Stopped by the user.
        case stopped
        /// Stopped because the Mac shut down or the user logged out. Goes on by itself.
        case interrupted
        /// The drive wasn't there.
        case unreachable
        /// Another computer was writing to the same backup.
        case busy
    }

    /// More than this aren't written down.
    static let mostWarnings = 200
    static let mostPaths = 50

    public init(started: Date, finished: Date, run: RunInfo? = nil) {
        self.started = started
        self.finished = finished
        self.run = run
    }

    public func count(_ kind: Change.Kind) -> Int64 {
        guard let run else { return 0 }
        let renamed = Int64(renamedFiles ?? 0)
        switch kind {
        case .new: return max(0, run.newFiles - renamed)
        case .changed: return run.changedFiles
        case .renamed: return renamed
        case .deleted: return max(0, run.removedFiles - renamed)
        }
    }
}

extension Home {
    private func activityPath(_ name: String) -> String { folder(name) + "/activity.jsonl" }
    /// Apart from the backups, so that nothing takes a cleanup for a backup that went well.
    private func cleanupPath(_ name: String) -> String { folder(name) + "/cleanups.jsonl" }

    /// Not being able to write the log is no reason for a backup to fail.
    func add(_ activity: Activity, to name: String) {
        var a = activity
        a.warnings = Array(a.warnings.prefix(Activity.mostWarnings))
        guard var line = try? JSON.encoder().encode(a) else { return }
        line.append(10)
        if let file = try? File(a.cleanup == nil ? activityPath(name) : cleanupPath(name), O_WRONLY | O_CREAT | O_APPEND) { try? file.write(line) }
    }

    func activities(_ name: String) -> [Activity] { read(activityPath(name)) }
    func cleanups(_ name: String) -> [Activity] { read(cleanupPath(name)) }

    private func read(_ path: String) -> [Activity] {
        let data = FileManager.default.contents(atPath: path) ?? Data()
        return data.split(separator: 10).compactMap { try? JSON.decoder().decode(Activity.self, from: Data($0)) }
    }

    /// Changes whenever something is added to the log.
    public func activityStamp(_ name: String) -> Int64 {
        [activityPath(name), cleanupPath(name)].reduce(0) { sum, path in
            var s = stat()
            return stat(path, &s) == 0 ? sum + s.st_size : sum
        }
    }
}

extension Repository {
    /// Newest first. Backups made before this Mac was connected are included.
    public func activity(limit: Int = 200) throws -> [Activity] {
        var all = home.activities(config.name)
        let logged = Set(all.compactMap { $0.run?.id })
        all += try completeRuns().filter { !logged.contains($0.id) }
            .map { Activity(started: $0.started, finished: $0.finished, run: $0) }
        return Array(all.sorted { $0.started > $1.started }.prefix(limit))
    }

    /// The same, with the cleanups.
    public func log(limit: Int = 200) throws -> [Activity] {
        Array((try activity(limit: limit) + home.cleanups(config.name)).sorted { $0.started > $1.started }.prefix(limit))
    }

    public func completeRuns() throws -> [RunInfo] {
        try catalog.runs(where: "complete=1 AND computer=?", [.int(shown()?.id ?? 0)]).reversed()
    }
}
