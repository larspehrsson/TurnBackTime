import CryptoKit
import Foundation

public struct BackupReport {
    public init() {}
    public var newFiles = 0
    public var changedFiles = 0
    public var unchangedFiles = 0
    public var removedFiles = 0
    /// Files that only got another name or place. Until the end, they are new and deleted ones.
    public var renamedFiles = 0
    public var bytesRead: Int64 = 0
    /// What was added to the share, after leaving out duplicates and compressing.
    public var bytesStored: Int64 = 0
    /// Recreatable folders that were left out.
    public var skippedFolders: [String] = []
    /// Folders that were left out because of a .gitignore file.
    public var ignored: [String] = []
    /// iCloud files whose contents aren't on this Mac.
    public var cloudOnly = 0
    /// Things that couldn't be backed up. Earlier versions of them are kept.
    public var warnings: [String] = []
    /// The drive wasn't there, so everything new is kept on this Mac for now.
    public var offline = false
    /// Files that didn't fit on this Mac, and wait for the drive.
    public var waitingFiles = 0
    public var waitingFileBytes: Int64 = 0
    public var waitingPaths: [String] = []
    /// What was kept on this Mac earlier, while it is copied to the drive.
    public var copied: Int64 = 0
    public var toCopy: Int64 = 0
    /// The file or folder that it is at now.
    public var current: String?
    /// The latest of what it found, oldest first.
    public private(set) var recent: [Change] = []
    private var found: Int64 = 0

    mutating func found(_ path: String, _ kind: Change.Kind, size: Int64? = nil) {
        found += 1
        recent.append(Change(id: found, path: path, kind: kind, size: size))
        if recent.count >= 400 { recent.removeFirst(200) }
    }

    /// Shows what another process does.
    public init(_ r: Running) {
        unchangedFiles = r.filesSeen
        (bytesRead, bytesStored, offline, copied, toCopy) = (r.bytesRead, r.bytesStored, r.offline, r.copied, r.toCopy)
        (current, recent) = (r.current, r.recent ?? [])
    }

    public var filesSeen: Int { newFiles + changedFiles + unchangedFiles + renamedFiles + waitingFiles }
}

public struct Cancelled: Error, CustomStringConvertible, LocalizedError {
    public var description: String { "Stopped" }
    public var errorDescription: String? { description }
}

/// Compares the sources with the catalog, and stores what's new.
public final class Backup {
    private let repo: Repository
    private var catalog: Catalog { repo.catalog }
    private let config: BackupConfig
    private let dryRun: Bool
    private let show: (BackupReport) -> Void
    private let cancelled: () -> Bool
    /// For a source.
    private let rules: FolderRules
    private let excludedPaths: Set<String>
    private var report = BackupReport()
    private var run: RunInfo
    private var ownFolders: Set<[UInt64]> = []
    private var own: Set<String> = []
    /// Links that were found, to follow after the sources.
    private var links: [(path: String, text: String)] = []
    /// Sources and followed links that were scanned, and the folders they are in.
    private var scanned: Set<String> = []
    private var aboveScanned: Set<String> = []

    static let chunkSize = 4 << 20
    private static let batchBytes: Int64 = 64 << 20
    private static let batchFiles = 1000

    private final class Pending {
        let path: String
        let node: Int64
        let info: stat
        let previous: Catalog.Child?
        var chunks: [Int64] = []
        var size: Int64 = 0
        var metadata: Data?
        var error: BackupError?

        init(path: String, node: Int64, info: stat, previous: Catalog.Child?) {
            self.path = path
            self.node = node
            self.info = info
            self.previous = previous
        }
    }

    private var pending: [Pending] = []
    private var pendingBytes: Int64 = 0
    private var foldersSeen = 0
    private var lastCommitBytes: Int64 = 0
    private var lastCommitTime = Date()
    private var lastShown = Date.distantPast
    /// Without the drive: how much may be added on this Mac.
    private var room: Int64?
    private var copies: WaitingCopies?
    private var copiesBefore: Int64 = 0
    private lazy var reader = repo.reader
    /// What waited here is copied in steps of this size, so an interruption costs little.
    private static let offlineCommitBytes: Int64 = 128 << 20

    private init(_ repo: Repository, dryRun: Bool, cancelled: @escaping () -> Bool, progress: @escaping (BackupReport) -> Void) {
        self.repo = repo
        config = repo.config
        self.dryRun = dryRun
        show = progress
        self.cancelled = cancelled
        rules = FolderRules(exclude: config.exclude, skipRegenerable: config.skipRegenerable, useGitignore: config.useGitignore)
        excludedPaths = Set(config.excludedPaths)
        run = RunInfo(id: 0, started: Date(), finished: Date(), complete: false)
    }

    /// Every attempt is added to the activity log, including the ones that fail. `away` is why
    /// the drive can't be reached, if the caller has just found that out.
    public static func run(_ repo: Repository, dryRun: Bool = false, log: (String) -> Void = { _ in },
                           cancelled: @escaping () -> Bool = { false }, cause: () -> Activity.Cause? = { nil }, away: Error? = nil,
                           progress: @escaping (BackupReport) -> Void = { _ in }) throws -> BackupReport {
        let backup = Backup(repo, dryRun: dryRun, cancelled: cancelled, progress: progress)
        if dryRun { return try backup.perform(away: nil, log: log) }
        var activity = Activity(started: Date(), finished: Date()), isRefused = false
        defer {
            // Trying every five minutes while another computer is busy, or the drive comes and goes, is one entry, not many.
            let isAgain = (activity.cause == .busy || activity.cause == .unreachable) && repo.home.activities(repo.config.name).last?.cause == activity.cause
            if !isAgain, !isRefused { repo.home.add(activity, to: repo.config.name) }
        }
        func fill() {
            activity.finished = Date()
            if repo.isOffline { activity.offline = true }
            if backup.report.renamedFiles > 0 { activity.renamedFiles = backup.report.renamedFiles }
            if backup.report.waitingFiles > 0 {
                (activity.waitingFiles, activity.diskFull) = (backup.report.waitingFiles, repo.isDiskFull)
                activity.waitingPaths = Array(backup.report.waitingPaths.prefix(Activity.mostPaths))
            }
        }
        do {
            let report = try backup.perform(away: away, log: log)
            activity.warnings = report.warnings
            activity.run = backup.run
            fill()
            return report
        } catch let problem {
            let error = repo.explainingFull(problem)
            activity.warnings = backup.report.warnings
            activity.error = "\(error)"
            activity.cancelled = error is Cancelled
            if activity.cancelled { activity.cause = cause() ?? .stopped }
            if error is Repository.Busy { activity.cause = .busy }
            // Another process on this Mac has it now. That is no attempt.
            isRefused = error is Repository.BusyHere
            if activity.cause == nil, repo.wentAway(error) { activity.cause = .unreachable }
            fill()
            throw error
        }
    }

    /// Read only what is on this Mac; never make iCloud download files.
    static func leaveCloudFilesAlone() {
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
    }

    private func perform(away: Error?, log: (String) -> Void) throws -> BackupReport {
        let backup = self
        Self.leaveCloudFilesAlone()
        if dryRun {
            guard let place = try repo.currentPlace() else {
                if repo.home.claim(config.name) != .new, let why = try repo.noPlace() { throw why }
                throw BackupError("This Mac isn't in the backup yet. The first real backup adds it")
            }
            repo.me = place
            try backup.scanSources()
            return backup.report
        }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "Backing up")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        defer { repo.endWriting() }
        // Only once we have the lock: until then, it can be about another process.
        var isShown = false
        defer { if isShown { repo.home.setRunning(nil, config.name) } }
        try repo.beginWriting(offline: true, away: away, log: log, cancelled: cancelled) { done, total in
            (report.copied, report.toCopy) = (done, total)
            show(report)
            setRunning(force: !isShown)
            isShown = true
        }
        report.offline = repo.isOffline
        report.warnings += repo.warnings
        if repo.isOffline {
            room = try repo.roomForWaiting()
            copies = WaitingCopies(repo.waitingFolder, adding: true)
            copiesBefore = copies?.size ?? 0
        }
        isShown = true
        setRunning(force: true)
        backup.run.computer = repo.me.id
        backup.run.id = (try repo.catalog.db.number("SELECT max(id) FROM runs") ?? 0) + 1
        try repo.catalog.put(backup.run)  // what is found refers to it
        do {
            try backup.scanSources()
            try backup.flush()
        } catch let stop as Cancelled {
            try backup.commit(final: false)  // keep what was done, so the next backup can go on from here
            throw stop
        }
        try backup.commit(final: true)
        let told = repo.warnings.count
        repo.finishWriting()
        report.warnings += repo.warnings.dropFirst(told)
        if report.newFiles > 0 && report.removedFiles > 0, let renamed = try? repo.renames(in: run.id).count {
            report.renamedFiles = renamed
            report.newFiles -= renamed
            report.removedFiles -= renamed
        }
        return backup.report
    }

    private func setRunning(force: Bool = false) {
        guard !dryRun, force || Date().timeIntervalSince(lastShown) > 1 else { return }
        lastShown = Date()
        repo.home.setRunning(Running(process: getpid(), started: run.started, filesSeen: report.filesSeen, bytesRead: report.bytesRead, bytesStored: report.bytesStored,
                                      offline: report.offline, copied: report.copied, toCopy: report.toCopy,
                                      current: report.current, recent: report.recent.suffix(200)), config.name)
    }

    private func commit(final: Bool) throws {
        report.bytesStored = repo.writer?.bytesWritten ?? 0
        run.finished = Date()
        run.complete = final
        run.newFiles = Int64(report.newFiles)
        run.changedFiles = Int64(report.changedFiles)
        run.removedFiles = Int64(report.removedFiles)
        run.bytesRead = report.bytesRead
        run.bytesStored = report.bytesStored
        let total = try catalog.db.query("""
            SELECT count(*), sum(v.size) FROM versions v JOIN runs r ON r.id=v.created_run
            WHERE v.ended_run IS NULL AND v.kind<>2 AND (r.computer=?1 OR r.id=?2)
            """, [.int(repo.me.id), .int(run.id)]) { ($0.int(0), $0.int(1)) }[0]
        (run.totalFiles, run.totalBytes) = total
        try catalog.put(run)
        try repo.commit(run: run)
        lastCommitBytes = repo.writer?.bytesWritten ?? 0
        lastCommitTime = Date()
    }

    // MARK: Finding changes

    private func scanSources() throws {
        // Never back up the backup, or the catalog while it is being written.
        for path in [repo.directory, repo.home.path] {
            let real = Disk.resolve(path) ?? path
            own.insert(real)
            if let s = try? Disk.status(real) { ownFolders.insert(Self.identity(s)) }
        }
        for source in config.sources {
            markScanned(source)
            var s = stat()
            guard lstat(source, &s) == 0 else {
                // The drive may just not be connected, so this doesn't count as deleted.
                warn("Source \(source) can't be read (\(String(cString: strerror(errno)))). What was backed up before is kept")
                continue
            }
            try scanRoot(source, info: s)
        }
        var roots = Set(config.sources)
        if config.followLinks {
            var next = 0
            while next < links.count {  // following a link can find more of them
                let link = links[next]
                next += 1
                switch goal(of: link) {
                case .skip(let reason): if let reason { warn(reason) }
                case .missing: break
                case .found(let path, let info):
                    guard !Self.isInside(path, scanned) else { continue }
                    markScanned(path)
                    try scanRoot(path, info: info)
                }
            }
            try addFollowed(to: &roots)
        }
        // Last, because only now it is known where the links lead.
        try removeOutside(roots, above: Self.above(roots), node: repo.me.root, path: "")
    }

    /// Scans something with the folders it is in, which aren't backed up themselves.
    private func scanRoot(_ path: String, info: stat) throws {
        if info.isCloudOnly && info.kind != S_IFDIR { report.cloudOnly += 1; return }
        var node = repo.me.root
        let parts = path.split(separator: "/").map(String.init)
        for part in parts.dropLast() {
            node = node < 0 ? -1 : try catalog.child(of: node, named: part) ?? newNode(node, part)
        }
        guard let name = parts.last else {
            return try scanFolder("/", node: node, rules: rules, device: info.st_dev)
        }
        let existing = node < 0 ? nil : try catalog.child(of: node, named: name)
        let child = try existing.flatMap { id in try catalog.children(of: node).first { $0.node == id } }
        try visit(path, name: name, parent: node, info: info, existing: child, inside: rules, device: info.st_dev)
    }

    // MARK: Symbolic links

    private enum Goal {
        /// Isn't followed, with something to tell the user if there is.
        case skip(String?)
        /// Doesn't exist, or its disk isn't connected. What was backed up before is kept.
        case missing(String)
        case found(String, stat)
    }

    private func goal(of link: (path: String, text: String)) -> Goal {
        let folder = (link.path as NSString).deletingLastPathComponent
        let path = Disk.settle(link.text.hasPrefix("/") ? link.text : Disk.join(folder, link.text))
        // What comes with macOS doesn't need a backup.
        for system in ["/System", "/usr", "/bin", "/sbin", "/dev"] where path == system || path.hasPrefix(system + "/") && !path.hasPrefix("/usr/local/") {
            return .skip(nil)
        }
        if Self.isInside(path, own) || Self.isInside(path, excludedPaths) { return .skip(nil) }
        var info = stat()
        guard lstat(path, &info) == 0 else { return .missing(path) }
        let name = (path as NSString).lastPathComponent, isFolder = info.kind == S_IFDIR
        if isFolder && Self.isInside(link.path, [path]) {
            return .skip("Didn't follow \(link.path): it points to a folder that it is in itself")
        }
        if rules.leavesOut(name, at: path, isFolder: isFolder) != nil { return .skip(nil) }
        if isFolder && config.skipRegenerable {
            let siblings = Set((try? Disk.list((path as NSString).deletingLastPathComponent)) ?? [])
            if Regenerable.matches(name, at: path, siblings: siblings) { return .skip(nil) }
        }
        var volume = statfs()
        if statfs(path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) == 0 {
            return .skip("Didn't follow \(link.path): it points to a network drive. Add \(path) as a source to back it up")
        }
        return .found(path, info)
    }

    /// Adds everything that links lead to. This uses the links in the catalog, because those
    /// include the ones that couldn't be read this time.
    private func addFollowed(to roots: inout Set<String>) throws {
        var waiting = try catalog.currentLinks(of: repo.me) + links
        while true {
            var later: [(path: String, text: String)] = [], found = false
            for link in waiting {
                guard Self.isInside(link.path, roots) else { later.append(link); continue }
                switch goal(of: link) {
                case .skip: break
                case .missing(let path), .found(let path, _): found = roots.insert(path).inserted || found
                }
            }
            if !found { return }
            waiting = later
        }
    }

    // MARK: Paths

    /// Whether `path` is one of the folders, or somewhere in one.
    private static func isInside(_ path: String, _ folders: Set<String>) -> Bool {
        if folders.isEmpty { return false }
        var p = path
        while true {
            if folders.contains(p) { return true }
            if p == "/" || p.isEmpty { return false }
            p = (p as NSString).deletingLastPathComponent
        }
    }

    /// All folders that contain one of the paths.
    private static func above(_ paths: Set<String>) -> Set<String> {
        var result: Set<String> = []
        for path in paths {
            var p = (path as NSString).deletingLastPathComponent
            while p != "/" && !p.isEmpty && result.insert(p).inserted { p = (p as NSString).deletingLastPathComponent }
        }
        return result
    }

    private func markScanned(_ path: String) {
        scanned.insert(path)
        aboveScanned.formUnion(Self.above([path]))
    }

    /// Ends versions of everything below a folder that isn't in one of the roots.
    private func removeOutside(_ roots: Set<String>, above: Set<String>, node: Int64, path: String) throws {
        if roots.contains("/") { return }
        for child in try catalog.children(of: node) {
            let childPath = path + "/" + child.name
            if roots.contains(childPath) { continue }
            if above.contains(childPath) {
                if let v = child.version, !dryRun { try catalog.end(version: v, run: run.id) }
                try removeOutside(roots, above: above, node: child.node, path: childPath)
            } else {
                try remove(child.node, childPath)
            }
        }
    }

    private func newNode(_ parent: Int64, _ name: String) throws -> Int64 {
        dryRun ? -1 : try catalog.addNode(parent: parent, name: name)
    }

    private func remove(_ node: Int64, _ path: String) throws {
        let before = report.removedFiles
        defer { if report.removedFiles > before { report.found(path, .deleted) } }
        for v in try catalog.currentVersions(under: node) {
            if v.kind != .folder { report.removedFiles += 1 }
            if !dryRun { try catalog.end(version: v.id, run: run.id) }
        }
    }

    private static func identity(_ s: stat) -> [UInt64] { [UInt64(bitPattern: Int64(s.st_dev)), s.st_ino] }

    private func progress(_ report: BackupReport) {
        show(report)
        setRunning()
    }

    private func warn(_ text: String) { report.warnings.append(text) }

    private func scanFolder(_ path: String, node: Int64, rules: FolderRules, device: dev_t) throws {
        if cancelled() { throw Cancelled() }
        report.current = path
        foldersSeen += 1
        if foldersSeen % 50 == 0 { progress(report) }
        let names: [String]
        do {
            names = try Disk.list(path)
        } catch let error as BackupError {
            // Not being able to look inside doesn't mean the contents are gone.
            if error.code != ENOENT { warn(error.message) }
            return
        }
        let siblings = Set(names), rules = rules.reading(path, names: siblings)
        if rules.isIgnoredItself { report.ignored.append(path) }  // not everything in it, one by one
        let known = node >= 0 ? try catalog.children(of: node) : []
        var present: Set<Int64> = []

        for (name, match) in zip(names, Self.match(names, known.map(\.name))) {
            let childPath = Disk.join(path, name)
            let existing = match.map { known[$0] }
            var s = stat()
            guard lstat(childPath, &s) == 0 else {
                if errno == ENOENT { continue }  // deleted just now
                warn("Can't read \(childPath): \(String(cString: strerror(errno)))")
                if let n = existing?.node { present.insert(n) }
                continue
            }
            if scanned.contains(childPath) {  // through a link, or as a source
                if let n = existing?.node { present.insert(n) }
                continue
            }
            let isFolder = s.kind == S_IFDIR
            if isFolder && ownFolders.contains(Self.identity(s)) { continue }
            if excludedPaths.contains(childPath) { continue }
            if let reason = rules.leavesOut(name, at: childPath, isFolder: isFolder) {
                if reason != .pattern && !rules.isIgnored { report.ignored.append(childPath) }
                continue
            }
            if isFolder && config.skipRegenerable && Regenerable.matches(name, at: childPath, siblings: siblings) {
                report.skippedFolders.append(childPath)
                continue
            }
            if s.isCloudOnly {
                report.cloudOnly += 1
                if let n = existing?.node { present.insert(n) }
                continue
            }
            if isFolder && s.st_dev != device {
                warn("Skipped \(childPath): it is on another disk. Add it as a source to back it up")
                if let n = existing?.node { present.insert(n) }
                continue
            }
            if let n = existing?.node { present.insert(n) }
            try visit(childPath, name: name, parent: node, info: s, existing: existing,
                      inside: isFolder ? rules.inside(name, at: childPath) : rules, device: device)
        }
        for c in known where !present.contains(c.node) {
            let childPath = Disk.join(path, c.name)
            if aboveScanned.contains(childPath) {
                // Left out itself, but something in it was scanned on its own.
                if let v = c.version, !dryRun { try catalog.end(version: v, run: run.id) }
                try removeOutside(scanned, above: aboveScanned, node: c.node, path: childPath)
            } else {
                try remove(c.node, childPath)
            }
        }
    }

    /// Which of the known names each name is. To Swift and to most disks, "é" is the same however it
    /// is written. Some network drives can have both next to each other.
    static func match(_ names: [String], _ known: [String]) -> [Int?] {
        let places = Dictionary(zip(known, known.indices), uniquingKeysWith: { a, _ in a })
        if places.count == known.count, Set(names).count == names.count { return names.map { places[$0] } }
        let exact = Dictionary(zip(known.map { Data($0.utf8) }, known.indices), uniquingKeysWith: { a, _ in a })
        var result = names.map { exact[Data($0.utf8)] }
        var free = Set(known.indices).subtracting(result.compactMap { $0 })
        for (i, name) in names.enumerated() where result[i] == nil {
            guard let place = free.filter({ known[$0] == name }).min() else { continue }
            result[i] = place
            free.remove(place)
        }
        return result
    }

    /// `inside` are the rules for what is in it, when it is a folder.
    private func visit(_ path: String, name: String, parent: Int64, info: stat, existing: Catalog.Child?,
                       inside: FolderRules, device: dev_t) throws {
        let kind: FileKind
        switch info.kind {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .folder
        case S_IFLNK: kind = .symlink
        default:  // sockets, pipes and devices have nothing to back up
            if let n = existing?.node { try remove(n, path) }
            return
        }
        if kind == .symlink && config.followLinks, let text = Disk.linkText(path) { links.append((path, text)) }
        var previous = existing
        if let was = existing?.kind, was != kind {
            try remove(existing!.node, path)
            previous?.version = nil
            previous?.kind = nil
        }
        let same = previous?.version != nil && previous!.modified == info.modified
            && previous!.changed == info.changed && previous!.mode == Int64(info.st_mode)
            && (kind == .folder || previous!.size == info.st_size)
        if kind != .folder {
            if same { report.unchangedFiles += 1; return }
            if dryRun {
                if previous?.version == nil { report.newFiles += 1 } else { report.changedFiles += 1 }
                report.bytesRead += info.st_size
                if report.filesSeen % 500 == 0 { progress(report) }
                return
            }
        }
        if kind == .file, let room = roomLeft, info.st_size > room - pendingBytes {
            // The version we have stays the current one, so the first backup with the drive takes it.
            report.waitingFiles += 1
            report.waitingFileBytes += info.st_size
            report.waitingPaths.append(path)
            return
        }
        let node = try existing?.node ?? newNode(parent, name)

        switch kind {
        case .file:
            pending.append(Pending(path: path, node: node, info: info, previous: previous))
            pendingBytes += info.st_size
            if pendingBytes >= Self.batchBytes || pending.count >= Self.batchFiles { try flush() }
        case .symlink:
            guard let target = Disk.linkText(path) else {
                if errno != ENOENT { warn("Can't read \(path): \(String(cString: strerror(errno)))") }
                return
            }
            guard let metadata = readMetadataOrWarn(path) else { return }
            let id = try metadata.data.map { try store([$0])[0] }
            if try save(path, node: node, previous: previous, kind: kind, info: info, link: target, metadata: id) {
                try keepCopies(path, metadata: id, metadata.data)
            }
        case .folder:
            if !same && !dryRun, let metadata = readMetadataOrWarn(path) {
                let id = try metadata.data.map { try store([$0])[0] }
                if try save(path, node: node, previous: previous, kind: kind, info: info, metadata: id) { try keepCopies(path, metadata: id, metadata.data) }
            }
            try scanFolder(path, node: node, rules: inside, device: device)
        }
    }

    /// As it is stored. The same metadata always gives the same data.
    static func readMetadata(_ path: String) throws -> Data? {
        let encoder = JSON.encoder()
        return try ExtendedMetadata.read(path).map { try encoder.encode($0) }
    }

    /// Nil when it can't be read, in which case what the catalog already knows is kept.
    private func readMetadataOrWarn(_ path: String) -> (data: Data?, Void)? {
        do {
            return (try Self.readMetadata(path), ())
        } catch {
            if (error as? BackupError)?.code != ENOENT { warn("\(error)") }
            return nil
        }
    }

    // MARK: Storing

    /// Records the state of one file. If only its dates, permissions or attributes changed,
    /// the current version is updated: a new version always means new contents.
    @discardableResult
    private func save(_ path: String, node: Int64, previous: Catalog.Child?, kind: FileKind, info: stat, size: Int64 = 0,
                      link: String? = nil, metadata: Int64?, chunks: [Int64] = []) throws -> Bool {
        var isNew = true
        var v = VersionRow(node: node, createdRun: run.id, kind: kind, size: kind == .symlink ? info.st_size : size,
                           modified: info.modified, changed: info.changed, born: info.born, mode: Int64(info.st_mode),
                           uid: Int64(info.st_uid), gid: Int64(info.st_gid), flags: Int64(info.st_flags),
                           link: link, metadata: metadata, chunks: chunks)
        if let old = previous?.version, let was = try catalog.versions(where: "id=?", [.int(old)]).first {
            if was.kind == kind && was.size == v.size && was.link == link && was.chunks == chunks {
                isNew = false
                v.id = was.id
                v.createdRun = was.createdRun
                if kind != .folder { report.unchangedFiles += 1 }
            } else {
                try catalog.end(version: old, run: run.id)
                report.changedFiles += 1
                report.found(path, .changed, size: v.size)
            }
        } else if kind != .folder {
            report.newFiles += 1
            report.found(path, .new, size: v.size)
        }
        try catalog.put(v)
        return isNew
    }

    /// What may still be added on this Mac. Nil when working with the drive.
    private var roomLeft: Int64? { room.map { $0 - (repo.writer?.bytesWritten ?? 0) - ((copies?.size ?? 0) - copiesBefore) } }

    /// Makes a new version complete on this Mac, so that it can be restored without the drive:
    /// pieces that the share has already are kept here too. At most half of the limit is used
    /// for that, because files that aren't backed up at all matter more.
    private func keepCopies(_ path: String, chunks: [Int64] = [], metadata: Int64?, _ data: Data?) throws {
        guard let copies, let roomLeft else { return }
        let cipher = repo.cipher
        var missing: [(object: Catalog.Object, piece: Int?)] = []
        for (i, id) in chunks.enumerated() { missing.append((try catalog.object(id), i)) }
        if let metadata { missing.append((try catalog.object(metadata), nil)) }
        missing.removeAll { reader.isWaiting($0.object.location) || copies.contains($0.object.hash) }
        let bytes = missing.reduce(0) { $0 + $1.object.raw }
        guard !missing.isEmpty, bytes <= roomLeft, copies.size + bytes <= Int64(config.offlineLimit) * 500_000_000 else { return }
        let source = chunks.isEmpty ? nil : try? File(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        for (object, piece) in missing where !copies.contains(object.hash) {
            try autoreleasepool {
                let data = piece == nil ? data : try? source?.read(at: Int64(piece!) * Int64(Self.chunkSize), count: Int(object.raw))
                guard let data, cipher.hash(data) == object.hash else { return }  // changed again since
                let (header, payload) = try cipher.pack(.object, data, hash: object.hash)
                try copies.add(header, payload)
            }
        }
    }

    private struct Job { var file: Pending; var offset: Int64; var length: Int }

    private func flush() throws {
        guard !pending.isEmpty else { return }
        let files = pending
        pending.removeAll()
        pendingBytes = 0

        DispatchQueue.concurrentPerform(iterations: files.count) { i in
            autoreleasepool {
                do { files[i].metadata = try Self.readMetadata(files[i].path) } catch { files[i].error = error as? BackupError ?? BackupError("\(error)") }
            }
        }
        // Files are read in pieces, a limited amount at a time, however large they are.
        var jobs: [Job] = []
        var bytes: Int64 = 0
        for file in files where file.error == nil {
            var offset: Int64 = 0
            while offset < file.info.st_size {
                let length = Int(min(Int64(Self.chunkSize), file.info.st_size - offset))
                jobs.append(Job(file: file, offset: offset, length: length))
                offset += Int64(length)
                bytes += Int64(length)
                if bytes >= Self.batchBytes {
                    try process(jobs)
                    jobs.removeAll()
                    bytes = 0
                    if cancelled() { throw Cancelled() }
                    // Pieces of a file that isn't finished are found again as duplicates
                    // if this backup is interrupted later.
                    try commitIfDue()
                }
            }
        }
        try process(jobs)
        for file in files { try finish(file) }
        progress(report)
        try commitIfDue()
    }

    private func commitIfDue() throws {
        let written = repo.writer?.bytesWritten ?? 0
        let step = repo.isOffline ? min(repo.commitBytes, Self.offlineCommitBytes) : repo.commitBytes
        if written - lastCommitBytes >= step || Date().timeIntervalSince(lastCommitTime) >= repo.commitSeconds {
            try commit(final: false)
        }
    }

    private func process(_ jobs: [Job]) throws {
        guard !jobs.isEmpty else { return }
        report.current = jobs[0].file.path
        progress(report)
        var results = [Result<(Data, Data), BackupError>](repeating: .success((Data(), Data())), count: jobs.count)
        let cipher = repo.cipher
        results.withUnsafeMutableBufferPointer { out in
            let out = UncheckedBox(out)
            DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
                autoreleasepool {
                    let job = jobs[i]
                    do {
                        let file = try File(job.file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                        let data = try file.read(at: job.offset, count: job.length)
                        out.value[i] = .success((data, cipher.hash(data)))
                    } catch {
                        out.value[i] = .failure(error as? BackupError ?? BackupError("\(error)"))
                    }
                }
            }
        }
        var contents: [Data] = [], hashes: [Data] = [], owners: [Pending] = []
        for (job, result) in zip(jobs, results) {
            switch result {
            case .failure(let error): job.file.error = job.file.error ?? error
            case .success(let (data, hash)):
                guard !data.isEmpty else { continue }  // the file got shorter
                contents.append(data)
                hashes.append(hash)
                owners.append(job.file)
            }
        }
        let ids = try store(contents, hashes: hashes)
        for i in ids.indices {
            owners[i].chunks.append(ids[i])
            owners[i].size += Int64(contents[i].count)
            report.bytesRead += Int64(contents[i].count)
        }
        report.bytesStored = repo.writer?.bytesWritten ?? 0
        progress(report)
    }

    /// Stores contents that aren't on the share yet and returns the object id for each.
    private func store(_ contents: [Data], hashes given: [Data]? = nil) throws -> [Int64] {
        let cipher = repo.cipher
        let hashes = given ?? contents.map(cipher.hash)
        var ids: [Data: Int64] = [:]
        var fresh: [Int] = []
        var queued: Set<Data> = []
        for (i, hash) in hashes.enumerated() where ids[hash] == nil && !queued.contains(hash) {
            if let id = try catalog.objectID(hash: hash) { ids[hash] = id } else { fresh.append(i); queued.insert(hash) }
        }
        var packed = [Result<(RecordHeader, Data), Error>?](repeating: nil, count: fresh.count)
        packed.withUnsafeMutableBufferPointer { out in
            let out = UncheckedBox(out)
            DispatchQueue.concurrentPerform(iterations: fresh.count) { n in
                autoreleasepool {
                    out.value[n] = Result { try cipher.pack(.object, contents[fresh[n]], hash: hashes[fresh[n]]) }
                }
            }
        }
        for (n, i) in fresh.enumerated() {
            let (header, payload) = try packed[n]!.get()
            let location = try repo.writer!.append(header, payload)
            ids[hashes[i]] = try catalog.addObject(hash: hashes[i], at: location, stored: header.storedLength, raw: header.rawLength)
        }
        return hashes.map { ids[$0]! }
    }

    private func finish(_ file: Pending) throws {
        if let error = file.error {
            if error.code == ENOENT {  // deleted while we were busy
                if file.previous?.version != nil { try remove(file.node, file.path) }
            } else {
                warn(error.message)  // the version we already have stays the current one
            }
            return
        }
        // If it changed while being read, this copy may mix old and new. It is saved with the
        // old date, so the next backup reads it again.
        var now = stat()
        let isMixed = lstat(file.path, &now) == 0 && (now.modified != file.info.modified || now.st_size != file.info.st_size || file.size != file.info.st_size)
        if isMixed {
            warn(file.path + Self.readsAgain)
        }
        let metadata = try file.metadata.map { try store([$0])[0] }
        let isNew = try save(file.path, node: file.node, previous: file.previous, kind: .file, info: file.info, size: file.size,
                             metadata: metadata, chunks: file.chunks)
        if isNew && !isMixed { try keepCopies(file.path, chunks: file.chunks, metadata: metadata, file.metadata) }
    }
}

/// Lets parallel workers write to separate slots of one array.
struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
