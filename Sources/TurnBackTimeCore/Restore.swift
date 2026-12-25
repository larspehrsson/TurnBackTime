import Foundation

public struct RestoreReport {
    public init() {}
    public var restored = 0
    public var bytes: Int64 = 0
    /// Files left alone because something already exists there.
    public var skipped: [String] = []
    public var failures: [String] = []
    /// The contents were restored, but not every detail about them.
    public var notes: [String] = []
    /// Which backup it is from. Nil for the newest version.
    public var backup: Date?
}

public final class Restore {
    public enum Selection {
        case latest
        case version(Int64)
        /// By the last backup before this.
        case at(Date)
        case run(Int64)
    }

    public struct Item {
        public var path: String
        public var selection: Selection
        public init(path: String, selection: Selection) { (self.path, self.selection) = (path, selection) }
    }

    /// Restores several files and folders to the same place, or each to where it was. This gets a line in
    /// the log, also when it fails, unless it is only a copy to look at.
    public static func run(_ repo: Repository, _ items: [Item], to folder: String? = nil, overwrite: Bool = false, isLogged: Bool = true,
                           progress: @escaping (RestoreReport) -> Void = { _ in }) throws -> RestoreReport {
        var total = RestoreReport(), activity = Activity(started: Date(), finished: Date()), entry = Activity.Restored(paths: items.map(\.path))
        (entry.folder, entry.overwrite) = (folder, overwrite)
        if repo.viewing != nil, let owner = try? repo.shown(), owner.id != (try? repo.currentPlace())?.id { entry.computer = owner.name }
        func log(_ error: Error?) {
            guard isLogged else { return }
            activity.finished = Date()
            activity.error = error.map { "\($0)" }
            activity.warnings = total.failures + total.notes
            activity.restored = entry
            repo.home.add(activity, to: repo.config.name)
        }
        do {
            for (i, item) in items.enumerated() {
                let r = try run(repo, path: item.path, selection: item.selection, to: folder, overwrite: overwrite) { now in
                    // Only the numbers: keeping the lists would copy them again for every file.
                    (entry.files, entry.bytes) = (total.restored + now.restored, total.bytes + now.bytes)
                    (entry.skipped, entry.failed) = (total.skipped.count + now.skipped.count, total.failures.count + now.failures.count)
                    var sum = now
                    (sum.restored, sum.bytes) = (entry.files, entry.bytes)
                    progress(sum)
                }
                total.restored += r.restored
                total.bytes += r.bytes
                total.skipped += r.skipped
                total.failures += r.failures
                total.notes += r.notes
                total.backup = i == 0 || total.backup == r.backup ? r.backup : nil
            }
        } catch {
            if !(error is PasswordNeeded) { log(error) }  // the same again follows, with the password
            throw error
        }
        (entry.files, entry.bytes, entry.skipped, entry.failed, entry.backup) = (total.restored, total.bytes, total.skipped.count, total.failures.count, total.backup)
        log(nil)
        return total
    }

    /// The end of the second, minute or day that somebody typed: the times that are shown leave out
    /// the rest of the second. Nil when it isn't a time.
    public static func time(_ text: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for (format, unit) in [("yyyy-MM-dd HH:mm:ss", Calendar.Component.second), ("yyyy-MM-dd HH:mm", .minute), ("yyyy-MM-dd", .day)] {
            f.dateFormat = format
            if let d = f.date(from: text) { return Calendar.current.date(byAdding: unit, value: 1, to: d) }
        }
        return nil
    }

    private let repo: Repository
    private var catalog: Catalog { repo.catalog }
    private var reader: FollowingReader?
    /// For what waited on this Mac when this began.
    private var local: DataReader?
    private let overwrite: Bool
    private let progress: (RestoreReport) -> Void
    private var report = RestoreReport()
    /// The state after this run is what gets restored.
    private var run: Int64 = .max

    private init(_ repo: Repository, overwrite: Bool, progress: @escaping (RestoreReport) -> Void) {
        self.repo = repo
        self.overwrite = overwrite
        self.progress = progress
    }

    /// Restores a file, or a folder with everything in it. Without `folder`, it goes back to
    /// where it came from. Existing files are only replaced when `overwrite` is set. Not in the log.
    public static func run(_ repo: Repository, path: String, selection: Selection = .latest, to folder: String? = nil,
                           overwrite: Bool = false, progress: @escaping (RestoreReport) -> Void = { _ in }) throws -> RestoreReport {
        let r = Restore(repo, overwrite: overwrite, progress: progress), reading = repo.keepFromCleanup()
        defer { withExtendedLifetime(reading) {} }
        // Everything comes from this one state of the catalog, also when that changes meanwhile.
        try repo.catalog.db.script("BEGIN")
        defer { try? repo.catalog.db.script("COMMIT") }
        let (node, path) = try repo.find(path)
        let name = (path as NSString).lastPathComponent
        guard name == "/" || Catalog.isName(name) else { throw BackupError("“\(name)” can't be the name of a file") }
        let target = folder.map { name == "/" ? $0 : Disk.join($0, name) } ?? path

        var version: VersionRow?
        switch selection {
        case .version(let id):
            guard let v = try r.catalog.versions(where: "id=? AND node=? AND kind<>2", [.int(id), .int(node)]).first
            else { throw BackupError("\(path) has no version \(id)") }
            version = v
            r.report.backup = try r.catalog.runs(where: "id=?", [.int(v.createdRun)]).first?.finished
        case .at(let date):
            guard let last = try r.catalog.runs(where: "finished<? AND computer=?", [.text(String(date.timeIntervalSince1970)), .int(repo.shown()?.id ?? 0)]).last
            else { throw BackupError("There is no backup from before \(date.formatted())") }
            r.run = last.id
            r.report.backup = last.finished
            version = try r.visible(node)
            if version == nil, try r.hasVersions(node) { throw BackupError("\(path) didn't exist in the backup of \(last.finished.formatted())") }
        case .run(let id):
            r.run = id
            r.report.backup = try r.catalog.runs(where: "id=?", [.int(id)]).first?.finished
            version = try r.visible(node)
            if version == nil, try r.hasVersions(node) { throw BackupError("\(path) isn't in that backup") }
        case .latest:
            version = try r.catalog.versions(where: "node=? ORDER BY id DESC LIMIT 1", [.int(node)]).first
            // Deleted: go back to just before it was.
            if let ended = version?.endedRun { r.run = ended - 1 }
        }
        let local = repo.reader
        let isFile = version != nil && version!.kind != .folder
        try repo.openForReading(onlyWaiting: isFile && repo.isOnThisMac(version!, local, withMetadata: true))
        (r.reader, r.local) = (try FollowingReader(repo.twin()), repo.reader)
        // Don't leave folders behind when there is nothing to put in them.
        if repo.isOffline, try !r.isAnythingHere(node, version, local) {
            let others = isFile ? try repo.versions(of: path).filter(\.isOnThisMac).count : 0
            throw BackupError("The backup drive is needed to restore \(isFile ? "this version of " : "")\(path), and it isn't connected"
                + (others > 0 ? ". \(others) other \(others == 1 ? "version" : "versions") of it can be restored from this Mac" : ""))
        }
        try makeFolders((target as NSString).deletingLastPathComponent)
        if let version, version.kind != .folder {
            try r.restore(version, to: target)
        } else {
            try r.restoreFolder(node, version, to: target)
        }
        return r.report
    }

    private static func makeFolders(_ path: String) throws {
        do { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) } catch {
            throw BackupError("Can't create \(path): \(error.localizedDescription)")
        }
    }

    private func hasVersions(_ node: Int64) throws -> Bool {
        try catalog.db.number("SELECT 1 FROM versions WHERE node=? LIMIT 1", [.int(node)]) != nil
    }

    /// Whether anything in here can be restored without the drive.
    private func isAnythingHere(_ node: Int64, _ version: VersionRow?, _ local: DataReader) throws -> Bool {
        if let version, version.kind != .folder { return try repo.isOnThisMac(version, local) }
        for child in try catalog.db.query("SELECT id FROM nodes WHERE parent=?", [.int(node)], { $0.int(0) }) {
            let v = try visible(child)
            if v == nil, try hasVersions(child) { continue }
            if try isAnythingHere(child, v, local) { return true }
        }
        return false
    }

    private static let visibleCondition = "created_run<=? AND (ended_run IS NULL OR ended_run>?)"

    private func visible(_ node: Int64) throws -> VersionRow? {
        try catalog.versions(where: "node=? AND \(Self.visibleCondition) ORDER BY id DESC LIMIT 1",
                             [.int(node), .int(run), .int(run)]).first
    }

    private func restoreFolder(_ node: Int64, _ version: VersionRow?, to target: String) throws {
        var created = false
        if mkdir(target, 0o700) == 0 {
            created = true
        } else {
            let code = errno
            // Follow no links here: restoring must not end up in some other folder.
            guard let s = try? Disk.status(target), s.kind == S_IFDIR else {
                try fail(target, code == EEXIST ? "something that isn't a folder is in the way" : String(cString: strerror(code)), code)
                return
            }
        }
        let children = try catalog.db.query("SELECT id, name FROM nodes WHERE parent=? ORDER BY id", [.int(node)]) { ($0.int(0), $0.text(1)) }
        for (child, name) in children {
            guard Catalog.isName(name) else { try fail(target, "something in it is called “\(name)”, which can't be the name of a file", nil); continue }
            let path = Disk.join(target, name)
            if let v = try visible(child) {
                if v.kind == .folder { try restoreFolder(child, v, to: path) } else { try restore(v, to: path) }
            } else if try !hasVersions(child) {
                try restoreFolder(child, nil, to: path)  // a folder above the sources
            }
        }
        // Last, because adding files changes a folder's date, and it may be read-only.
        if let version, created || overwrite { applyDetails(version, to: target)(target) }
    }

    private func fail(_ path: String, _ reason: String, _ code: Int32?) throws {
        if code == ENOSPC || code == EDQUOT { throw BackupError("Stopped: there is no space left to restore \(path)", code: code) }
        report.failures.append("\(path): \(reason)")
    }

    private func restore(_ v: VersionRow, to target: String) throws {
        if Disk.exists(target) {
            guard overwrite else { report.skipped.append(target); return }
            if (try? Disk.status(target))?.kind == S_IFDIR { try fail(target, "a folder is in the way", nil); return }
        }
        // Build it next to its destination, then move it into place, so a failure never
        // leaves half a file or loses the one that was there.
        let temp = Disk.join((target as NSString).deletingLastPathComponent, ".turnbacktime-\(UUID().uuidString)")
        do {
            if v.kind == .symlink {
                guard symlink(v.link ?? "", temp) == 0 else { throw BackupError.posix("Can't create", target) }
            } else {
                try writeContents(v, to: temp)
            }
            let protection = applyDetails(v, to: temp)
            if overwrite {
                guard rename(temp, target) == 0 else { throw BackupError.posix("Can't replace", target) }
            } else if renamex_np(temp, target, UInt32(RENAME_EXCL)) != 0 {
                // Not every network drive has a "don't replace" rename.
                guard errno == ENOTSUP || errno == EINVAL, !Disk.exists(target), rename(temp, target) == 0
                else { throw BackupError.posix("Can't create", target) }
            }
            protection(target)
            report.restored += 1
            report.bytes += v.kind == .file ? v.size : 0
            progress(report)
        } catch let error as BackupError {
            unlink(temp)
            try fail(target, error.message, error.code)
        } catch let error as Repository.BehindTheShare {
            unlink(temp)
            try fail(target, "\(error)", nil)
        }
    }

    /// The state that is being restored says what it has to be. Where that is, the catalog as it is now
    /// says, because a cleanup on another computer can move it meanwhile.
    private func contents(of id: Int64) throws -> Data {
        let o = try catalog.object(id), now = reader!.repo.catalog
        // Another process may be adding this to the backup now. Until that is done, only the folder here has it.
        if let local, local.isWaiting(o.location), let content = try? local.contents(of: o) { return content }
        do {
            return try reader!.reading { try $0.contents(of: now.objectID(hash: o.hash).map(now.object) ?? o) }
        } catch let error as BackupError {
            guard try now.head().sequence > 0, try now.objectID(hash: o.hash) == nil else { throw error }
            throw BackupError("This version isn't in the backup any more, because of a cleanup on another computer")
        }
    }

    private func writeContents(_ v: VersionRow, to path: String) throws {
        let file = try File(path, O_WRONLY | O_CREAT | O_EXCL)
        var size: Int64 = 0
        for id in v.chunks {
            let content = try contents(of: id)
            size += Int64(content.count)
            if content.count > 65536 && content.isAllZero {
                // Leave a hole, so disk images with empty space stay small.
                guard lseek(file.fd, off_t(content.count), SEEK_CUR) >= 0 else { throw BackupError.posix("Can't write", path) }
            } else {
                try file.write(content)
            }
        }
        guard size == v.size else { throw BackupError("The stored size doesn't match") }
        guard ftruncate(file.fd, size) == 0 else { throw BackupError.posix("Can't write", path) }
    }

    /// Sets dates, permissions and attributes. Returns what must wait until the file is in its
    /// final place: access lists and flags can forbid moving it.
    private func applyDetails(_ v: VersionRow, to path: String) -> (String) -> Void {
        var metadata: ExtendedMetadata?
        if let id = v.metadata {
            do {
                let data = try contents(of: id)
                metadata = try JSON.decoder().decode(ExtendedMetadata.self, from: data)
                report.notes += metadata!.applyAttributes(to: path).map { "\(path): \($0)" }
            } catch {
                report.notes.append("\(path): attributes couldn't be read (\(error))")
            }
        }
        // Only an administrator can give files to someone else; otherwise they become the user's.
        _ = lchown(path, uid_t(truncatingIfNeeded: v.uid), gid_t(truncatingIfNeeded: v.gid))
        var mode = mode_t(v.mode & 0o7777)
        if let s = try? Disk.status(path), Int64(s.st_uid) != v.uid || Int64(s.st_gid) != v.gid {
            mode &= 0o1777  // never "run as owner" for a different owner
        }
        if lchmod(path, mode) != 0 { report.notes.append("\(path): permissions: \(String(cString: strerror(errno)))") }
        if !FileTimes.set(path, modified: v.modified, born: v.born) { report.notes.append("\(path): dates: \(String(cString: strerror(errno)))") }
        return { [self] final in
            report.notes += metadata?.applyACL(to: final).map { "\(final): \($0)" } ?? []
            applyFlags(v, to: final)
        }
    }

    private func applyFlags(_ v: VersionRow, to path: String) {
        let flags = FileTimes.restorableFlags(v.flags)
        if flags != 0 && lchflags(path, flags) != 0 { report.notes.append("\(path): flags: \(String(cString: strerror(errno)))") }
    }
}
