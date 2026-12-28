import Foundation

/// One attempt at a backup, a cleanup or a restore.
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
    /// Whether that was because of the disk, and not because of the limit in the settings.
    public var diskFull: Bool?
    /// Files that only got another name or place. `run` counts each as a new and a deleted one.
    public var renamedFiles: Int?
    /// Only there when it was a cleanup.
    public var cleanup: Cleanup?
    /// Only there when it was a restore.
    public var restored: Restored?

    public struct Cleanup: Codable, Equatable {
        public var versions: Int64 = 0
        public var freed: Int64 = 0
        public init(versions: Int64 = 0, freed: Int64 = 0) { (self.versions, self.freed) = (versions, freed) }
    }

    public struct Restored: Codable, Equatable {
        /// What was chosen, as full paths. Only the first of them when there are many.
        public var paths: [String]
        public var items: Int
        /// Nil when it went back to where it was.
        public var folder: String?
        /// Whether that replaced files that were there.
        public var overwrite = false
        /// Which backup it is from. Nil for the newest version.
        public var backup: Date?
        /// Whose files they are, when that is another computer.
        public var computer: String?
        public var files = 0
        public var bytes: Int64 = 0
        /// Left alone, because they were there already.
        public var skipped = 0
        public var failed = 0

        public init(paths: [String]) { (self.paths, items) = (Array(paths.prefix(Activity.mostPaths)), paths.count) }
    }

    public enum Cause: String, Codable {
        /// Stopped by the user.
        case stopped
        /// Stopped because the Mac shut down or the user logged out. Goes on by itself.
        case interrupted
        /// The drive wasn't there, or went away halfway.
        case unreachable
        /// Another computer was writing to the same backup.
        case busy
    }

    /// More than this aren't written down.
    public static let mostWarnings = 200
    static let mostPaths = 50

    public init(started: Date, finished: Date, run: RunInfo? = nil) {
        self.started = started
        self.finished = finished
        self.run = run
    }

    /// Something that trying again may not solve.
    var isFailure: Bool { error != nil && cause == nil && !cancelled }

    /// By the user, who doesn't want it to start again five minutes later.
    var isStopped: Bool { cancelled && cause != .interrupted }

    /// A few minutes are no mistake.
    static let clockMargin = 300.0

    /// Written while the clock was ahead. So nobody knows when it really was, and until that date it
    /// would look as if everything was just done.
    func isAhead(of now: Date) -> Bool { finished > now + Self.clockMargin }

    /// Why files didn't fit on this Mac. An older version didn't write that down.
    public func whyNoRoom(_ config: BackupConfig) -> String {
        switch diskFull {
        case true?: "this Mac's disk is nearly full"
        case false?: "only \(config.offlineLimit) GB may wait on this Mac"
        case nil: "there isn't enough room on this Mac"
        }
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
    private func restorePath(_ name: String) -> String { folder(name) + "/restores.jsonl" }

    /// Not being able to write the log is no reason for a backup to fail.
    func add(_ activity: Activity, to name: String) {
        var a = activity
        a.warnings = Array(a.warnings.prefix(Activity.mostWarnings))
        guard var line = try? JSON.encoder().encode(a) else { return }
        line.append(10)
        let path = a.restored != nil ? restorePath(name) : a.cleanup != nil ? cleanupPath(name) : activityPath(name)
        guard let file = openLog(path) else { return }
        defer { withExtendedLifetime(file) {} }  // it has the lock
        try? file.write(line)
        var s = stat()
        if fstat(file.fd, &s) == 0, s.st_size > Self.mostLogBytes { shorten(path) }
    }

    /// Every look at the schedule reads the log, so it can't grow forever. Tests change it.
    static var mostLogBytes = 4_000_000

    /// Locked, because another process may add a line or shorten it at the same moment. Shortening puts
    /// a new file in its place, and then the line has to go there.
    private func openLog(_ path: String) -> File? {
        while let file = try? File(path, O_WRONLY | O_CREAT | O_APPEND) {
            flock(file.fd, LOCK_EX)
            var a = stat(), b = stat()
            if fstat(file.fd, &a) != 0 || stat(path, &b) != 0 || a.st_ino == b.st_ino { return file }
        }
        return nil
    }

    /// Leaves out the oldest lines, but never of the newest 200, which the app shows. From before that it
    /// keeps the last backup that went well, and the last one on the drive, which the schedule needs.
    private func shorten(_ path: String) {
        guard let data = FileManager.default.contents(atPath: path) else { return }
        let lines = data.split(separator: 10), now = Date()
        var first = lines.count, size = 0
        while first > 0, lines.count - first < 200 || size + lines[first - 1].count < Self.mostLogBytes / 2 {
            first -= 1
            size += lines[first].count + 1
        }
        func last(_ isWanted: (Activity) -> Bool) -> Int? {
            lines[..<first].lastIndex { line in
                guard let a = try? JSON.decoder().decode(Activity.self, from: Data(line)) else { return false }
                return a.error == nil && !a.isAhead(of: now) && isWanted(a)
            }
        }
        let older = Set([last { _ in true }, last { $0.offline != true }].compactMap { $0 }).sorted()
        guard older.count < first else { return }
        let kept = (older.map { lines[$0] } + lines[first...]).reduce(into: Data()) { $0 += $1 + [10] }
        // When the disk is full, it stays as it is.
        do { try Disk.writeAtomically(kept, to: path) } catch { unlink(path + ".tmp") }
    }

    func activities(_ name: String) -> [Activity] { read(activityPath(name)) }
    func cleanups(_ name: String) -> [Activity] { read(cleanupPath(name)) }
    func restores(_ name: String) -> [Activity] { read(restorePath(name)) }

    private func read(_ path: String) -> [Activity] {
        let data = FileManager.default.contents(atPath: path) ?? Data()
        return data.split(separator: 10).compactMap { try? JSON.decoder().decode(Activity.self, from: Data($0)) }
    }

    /// Changes whenever a backup or cleanup is added to the log.
    public func activityStamp(_ name: String) -> Int64 { stamp([activityPath(name), cleanupPath(name)]) }
    /// The same for a restore, which changes nothing in the backup.
    public func restoreStamp(_ name: String) -> Int64 { stamp([restorePath(name)]) }

    private func stamp(_ paths: [String]) -> Int64 {
        paths.reduce(0) { sum, path in
            var s = stat()
            // Not only the size: a line can take the place of an older one.
            return stat(path, &s) == 0 ? sum &+ s.st_size &+ s.modified : sum
        }
    }
}

extension Repository {
    /// Newest first. Backups made before this Mac was connected are included.
    public func activity(limit: Int = 200) throws -> [Activity] {
        var all = home.activities(config.name)
        // Not by number: one made without the drive can have another one since.
        func time(_ run: RunInfo) -> Double { (run.started.timeIntervalSince1970 * 100).rounded() }
        let logged = Set(all.compactMap(\.run).map(time))
        all += try completeRuns().filter { run in ![-1, 0, 1].contains { logged.contains(time(run) + $0) } }
            .map { Activity(started: $0.started, finished: $0.finished, run: $0) }
        return Array(all.sorted { $0.started > $1.started }.prefix(limit))
    }

    /// The same, with the cleanups and restores.
    public func log(limit: Int = 200) throws -> [Activity] {
        Array((try activity(limit: limit) + home.cleanups(config.name) + home.restores(config.name)).sorted { $0.started > $1.started }.prefix(limit))
    }

    public func completeRuns() throws -> [RunInfo] {
        try catalog.runs(where: "complete=1 AND computer=?", [.int(shown()?.id ?? 0)]).reversed()
    }
}
