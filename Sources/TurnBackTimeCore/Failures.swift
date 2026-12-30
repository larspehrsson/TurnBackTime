import Foundation

/// A file or folder that a backup couldn't read, or a file that changed while it was read. What was backed up of it
/// before is kept.
public struct Failure: Identifiable, Hashable, Sendable {
    public var path: String
    public var isFolder: Bool
    /// The errno. See `reason` for what it means. Nil when it changed while it was read, or is on another disk.
    public var code: Int32?
    /// Skipped because it is on another disk or mounted volume.
    public var isOtherDisk = false
    /// Only dates, permissions and the like of a folder, so what is in it can still be in the backup.
    var isAboutAttributes = false

    public var id: String { path }

    public var isChanged: Bool { code == nil && !isOtherDisk }

    /// By macOS itself. That is something else than a file of another user, which nothing here can solve.
    public var isProtected: Bool { code == EPERM }

    public var reason: String {
        if isOtherDisk { return "On another disk" }
        return switch code {
        case nil: "Changed during the backup"
        case EPERM: "Protected by macOS"
        case EACCES: "No permission"
        case let code?: String(cString: strerror(code))
        }
    }

    public var explanation: String {
        isOtherDisk ? "On another disk. Add it as a source to back it up" : reason
    }

    public var warning: String {
        if isOtherDisk { return Backup.otherDisk.start + path + Backup.otherDisk.end }
        return isChanged ? path + Backup.readsAgain : "Can't read \(path): \(reason)"
    }

    /// Whether a backup could read it now.
    public static func canRead(_ path: String) -> Bool {
        do {
            _ = try Backup.readMetadata(path)
            if Disk.linkText(path) == nil { _ = try File(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
            return true
        } catch { return false }
    }
}

extension Failure {
    private static let codes = Dictionary((1...ELAST).map { (String(cString: strerror($0)), $0) }, uniquingKeysWith: { a, _ in a })
    private static let starts = ["Can't read attributes of ", "Can't open folder ", "Can't list folder ", "Can't open ", "Can't read "]
    private static let source = (start: "Source ", middle: " can't be read (", end: "). What was backed up before is kept")

    /// What a warning of a backup is about. Nil when it isn't about one file or folder. The log only has the
    /// text, also from before there was a list of these.
    init?(warning w: String) {
        if w.hasPrefix("/"), w.hasSuffix(Backup.readsAgain) {
            self.init(path: String(w.dropLast(Backup.readsAgain.count)), isFolder: false, code: nil)
            return
        }
        if w.count > Backup.otherDisk.start.count + Backup.otherDisk.end.count, w.hasPrefix(Backup.otherDisk.start), w.hasSuffix(Backup.otherDisk.end) {
            let path = String(w.dropFirst(Backup.otherDisk.start.count).dropLast(Backup.otherDisk.end.count))
            guard path.hasPrefix("/") else { return nil }
            self.init(path: path, isFolder: true, code: nil, isOtherDisk: true)
            return
        }
        if w.hasPrefix(Self.source.start), w.hasSuffix(Self.source.end), let middle = w.range(of: Self.source.middle, options: .backwards),
            let code = Self.codes[String(w[middle.upperBound...].dropLast(Self.source.end.count))] {
            self.init(path: String(w[..<middle.lowerBound].dropFirst(Self.source.start.count)), isFolder: true, code: code)
            return
        }
        guard let start = Self.starts.first(where: w.hasPrefix), let colon = w.range(of: ": ", options: .backwards), let code = Self.codes[String(w[colon.upperBound...])] else { return nil }
        let path = String(w[..<colon.lowerBound].dropFirst(start.count))
        guard path.hasPrefix("/") else { return nil }
        self.init(path: path, isFolder: start.contains("folder"), code: code)
        if start.contains("attributes") {
            var s = stat()
            let isThere = lstat(path, &s) == 0
            isFolder = isThere && s.kind == S_IFDIR
            isAboutAttributes = isFolder || !isThere
        }
    }

    /// The files and folders in the warnings of a backup, by path, and the warnings about something else.
    public static func sorted(from warnings: [String]) -> (failures: [Failure], others: [String]) {
        var found: [String: Failure] = [:], others: [String] = []
        for w in warnings {
            guard let f = Failure(warning: w) else { others.append(w); continue }
            // A folder can have both. That it can't be opened says more.
            if found[f.path]?.isAboutAttributes != false { found[f.path] = f }
        }
        return (found.values.sorted { $0.path < $1.path }, others)
    }
}

extension Backup {
    /// Files and folders in the sources that macOS didn't let us read, from the warnings of a backup.
    public static func notAllowed(in warnings: [String], _ config: BackupConfig) -> [String] { notAllowed(Failure.sorted(from: warnings).failures, config) }

    public static func notAllowed(_ failures: [Failure], _ config: BackupConfig) -> [String] {
        let left = config.leftOut(of: failures), sources = Set(config.sources)
        return failures.filter { f in
            [EACCES, EPERM].contains(f.code) && !f.isAboutAttributes && !sources.contains(f.path) && isInside(f.path, sources) && !left.contains(f.id)
        }.map(\.path).sorted()
    }
}
