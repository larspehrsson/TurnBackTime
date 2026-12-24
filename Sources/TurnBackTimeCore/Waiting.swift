import Foundation

// Backing up without the drive.
//
// What is new is written to `waiting` in this Mac's folder for the backup, exactly as it would
// be on the share: the data file there continues where the share's one ends, with a hole for
// everything before that. The catalog already refers to the final locations. When the drive is
// back, those bytes are appended to the files on the share, one commit at a time.
//
// If the backup on the share changed in the meantime, the locations are taken by something else.
// Then the catalog is moved in with the waiting data, a new one is loaded from the share, and
// the versions that were made here are added to that as new ones.

/// Pieces that the share has already, kept here as well. Without them, a version made without
/// the drive that changed only a part of a large file couldn't be restored without the drive.
/// They are never copied to the share, and go when everything else is copied.
final class WaitingCopies {
    private let file: File
    private var places: [Data: Int64] = [:]
    private(set) var size: Int64 = 0

    static func path(_ folder: String) -> String { folder + "/copies" }

    /// Nil when there are none, unless they are going to be added.
    init?(_ folder: String, adding: Bool = false) {
        guard let f = try? File(Self.path(folder), adding ? O_RDWR | O_CREAT : O_RDONLY) else { return nil }
        file = f
        while let h = (try? f.read(at: size, count: RecordHeader.size)).flatMap(RecordHeader.init),
            let end = try? f.size(), size + Int64(RecordHeader.size) + h.storedLength <= end {
            places[h.hash] = size
            size += Int64(RecordHeader.size) + h.storedLength
        }
    }

    func contains(_ hash: Data) -> Bool { places[hash] != nil }

    func record(_ hash: Data) throws -> (RecordHeader, Data)? {
        guard let place = places[hash], let h = RecordHeader(try file.read(at: place, count: RecordHeader.size)), h.hash == hash else { return nil }
        return (h, try file.read(at: place + Int64(RecordHeader.size), count: Int(h.storedLength)))
    }

    func add(_ header: RecordHeader, _ payload: Data) throws {
        guard lseek(file.fd, size, SEEK_SET) == size else { throw BackupError.posix("Can't write", file.path) }
        try file.write(header.encoded() + payload)
        places[header.hash] = size
        size += Int64(RecordHeader.size + payload.count)
    }
}

extension Repository {
    var waitingFolder: String { home.folder(config.name) + "/waiting" }
    private var movedCatalog: String { waitingFolder + "/catalog" }

    /// Whether the waiting data has its own catalog, and must be merged. With a base, moving it
    /// was interrupted, and starts again.
    var isMoved: Bool { Disk.exists(movedCatalog) && ((try? catalog.base()) ?? nil) == nil }

    /// How much waits on this Mac to be copied to the drive.
    public func waitingBytes() throws -> Int64 {
        guard let base = try catalog.base() else { return 0 }
        let head = try catalog.head()
        let files = (try? dataFiles(in: waitingFolder)) ?? [:]
        return files.reduce(0) { sum, file in
            guard file.key >= base.end.file, file.key <= head.end.file else { return sum }
            let from = file.key == base.end.file ? base.end.offset : 0
            return sum + max(0, (file.key == head.end.file ? head.end.offset : file.value) - from)
        }
    }

    /// When the first of it was made.
    func waitingSince() throws -> Date? {
        guard let run = try catalog.meta("share_run") else { return nil }
        return try catalog.runs(where: "id>?", [.int(run)]).first?.started
    }

    /// How much more fits: up to the limit, and never the last 10% of the disk.
    func roomForWaiting() throws -> Int64 {
        if let roomForTests { return roomForTests }
        let copies = (try? Disk.status(WaitingCopies.path(waitingFolder)).st_size) ?? 0
        let left = Int64(config.offlineLimit) * 1_000_000_000 - (try waitingBytes()) - copies
        let disk = try Self.diskForTests ?? disk()
        return max(0, min(left, disk.free - disk.total / 10))
    }

    private func disk() throws -> (free: Int64, total: Int64) {
        let disk = try URL(fileURLWithPath: home.path).resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        // The first one counts what macOS clears when needed, as Finder does. Not every disk has it.
        let free = max(disk.volumeAvailableCapacityForImportantUsage ?? 0, Int64(disk.volumeAvailableCapacity ?? 0))
        return (free, Int64(disk.volumeTotalCapacity ?? 0))
    }

    /// Whether this version can be restored without the drive.
    func isOnThisMac(_ v: VersionRow, _ reader: DataReader, withMetadata: Bool = false) throws -> Bool {
        let needed = v.chunks + (withMetadata ? v.metadata.map { [$0] } ?? [] : [])
        return try needed.allSatisfy { reader.isHere(try catalog.object($0)) }
    }

    /// Looks for the drive, and connects to it if that is possible.
    public func isDriveAway() -> Bool { unreachable() != nil }

    /// Makes sure there is a data file to continue in.
    func prepareWaiting() throws {
        guard try catalog.base() == nil else { return }
        guard !isMoved else { throw BackupError("The backup drive is needed to finish copying what was waiting") }
        try removeWaiting()
        do {
            try FileManager.default.createDirectory(atPath: waitingFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { throw BackupError("Can't create \(waitingFolder): \(error.localizedDescription)") }
        let end = try catalog.head().end
        let file = try File(Disk.join(waitingFolder, DataFile.name(end.file)), O_RDWR | O_CREAT | O_EXCL)
        guard ftruncate(file.fd, end.offset) == 0 else { throw BackupError.posix("Can't write", file.path) }
        try file.sync()
    }

    private func removeWaiting() throws {
        guard Disk.exists(waitingFolder) else { return }
        do { try FileManager.default.removeItem(atPath: waitingFolder) } catch {
            throw BackupError("Can't remove \(waitingFolder): \(error.localizedDescription)")
        }
    }

    // MARK: Copying to the share

    /// The commits that were made here, oldest first.
    private func waitingCommits(_ local: DataReader, after base: Catalog.Head) throws -> [Catalog.Head] {
        var result: [Catalog.Head] = []
        var next: Location? = try catalog.head().commit, hash = try catalog.headHash()
        while let location = next {
            guard let h = RecordHeader(try local.bytes(at: location, count: RecordHeader.size)) else { throw BackupError("Damaged record in \(waitingFolder)") }
            let c = try readCommit(local, location, hash)
            guard c.sequence > base.sequence else { break }
            let end = location.offset + Int64(RecordHeader.size) + h.storedLength + Int64(Trailer.size)
            result.append(.init(sequence: c.sequence, commit: location, end: Location(file: location.file, offset: end)))
            (next, hash) = c.sequence == base.sequence + 1 ? (nil, nil) : (c.previous, c.previousHash)
        }
        guard result.last?.sequence == base.sequence + 1 else { throw BackupError("A list in \(waitingFolder) is missing") }
        return result.reversed()
    }

    /// Copies everything that waits to the share. Interrupted at any point, it goes on after the
    /// last commit that was copied completely.
    func copyWaiting(log: (String) -> Void, cancelled: () -> Bool, progress: (Int64, Int64) -> Void) throws {
        guard var base = try catalog.base() else {
            if !isMoved { try removeWaiting() }  // left over from just after copying the last of it
            return
        }
        let files = try dataFiles()
        let share = DataReader(directory: directory, cipher: cipher)
        let local = DataReader(directory: waitingFolder, cipher: cipher)
        let same = try hasCommit(base, share, files)
        let newest = try newestCommit(share, files: files, after: base)
        guard same || (newest?.0.sequence ?? 0) > base.sequence else { throw mismatch }
        if !same, let (trailer, file) = newest { try check(trailer, in: file, share) }
        var commits: [Catalog.Head]
        do { commits = try waitingCommits(local, after: base) } catch {
            throw BackupError("What was waiting on this Mac is damaged (\(error)). To go on with what is still good, run: turnback rebuild --backup \"\(config.name)\"")
        }

        if tookOver && newest == nil {
            // Its place can still be written to by the computer that we took over from.
            try moveWaitingAside()
            try transaction { try catalog.clear() }
            return try loadFromShare(log: log)
        }
        if let (trailer, file) = newest {
            // Ours, if we stopped after copying it but before writing that down.
            let location = Location(file: file, offset: trailer.commitOffset)
            if same, !tookOver, let i = commits.firstIndex(where: { $0.sequence == trailer.sequence && $0.commit == location }),
                try share.record(at: location, expecting: .commit).payload == local.record(at: location, expecting: .commit).payload {
                // If not everything arrived well, all of it is copied again.
                if try hasArrived(from: base.end, to: commits[i].end, cancelled: cancelled) {
                    base = commits[i]
                    commits.removeFirst(i + 1)
                    try transaction { try catalog.setBase(base) }
                }
            } else {
                log("The backup changed in the meantime. Adding what was waiting on this Mac to it")
                try moveWaitingAside()
                try transaction { try catalog.clear() }
                return try loadFromShare(log: log)
            }
        }

        let total = try waitingBytes()
        if !commits.isEmpty { log("Copying what was waiting on this Mac") }
        for number in files.keys where number > base.end.file {
            try confirmLock()
            try Disk.discard(Disk.join(directory, DataFile.name(number)))
        }
        var done: Int64 = 0
        for commit in commits {
            try copy(from: base.end, to: commit.end) { bytes in
                if cancelled() { throw Cancelled() }
                done += bytes
                progress(done, total)
                if let limit = failAfterCopying, done > limit { throw BackupError("Simulated disconnect", code: EIO) }
            }
            // Nothing is deleted here before it is known to be there.
            guard try hasArrived(from: base.end, to: commit.end, cancelled: cancelled) else {
                throw BackupError("What was copied to the drive isn't the same as on this Mac. The next backup copies it again")
            }
            // Nor when another computer took over just before the last of it, because then it doesn't count.
            try confirmLock()
            if failBeforeForgettingCopied { throw BackupError("Simulated crash") }
            try transaction { try catalog.setBase(commit) }
            for number in base.end.file..<commit.end.file { unlink(Disk.join(waitingFolder, DataFile.name(number))) }
            base = commit
        }
        try transaction { try catalog.clearBase() }
        try removeWaiting()
    }

    /// The pieces of the data files between two places.
    private func parts(from start: Location, to end: Location) throws -> [(name: String, from: Int64, to: Int64)] {
        try (start.file...end.file).map { number in
            let name = DataFile.name(number)
            let size = try Disk.status(Disk.join(waitingFolder, name)).st_size
            return (name, number == start.file ? start.offset : 0, number == end.file ? end.offset : size)
        }
    }

    private static let block: Int64 = 8 << 20

    /// Appends one commit to the share.
    private func copy(from start: Location, to end: Location, step: (Int64) throws -> Void) throws {
        // The last file has the trailer, so everything before it is safe on the share first.
        let parts = try parts(from: start, to: end)
        for (i, part) in parts.enumerated() {
            let source = try File(Disk.join(waitingFolder, part.name), O_RDONLY)
            let path = Disk.join(directory, part.name)
            try confirmLock()
            // What was left of an earlier attempt is gone already, so a file that exists is another computer's.
            let target = try File(path, i == 0 ? O_RDWR : O_RDWR | O_CREAT | O_EXCL)
            guard try target.size() >= part.from else { throw BackupError("\(path) is shorter than expected") }
            guard ftruncate(target.fd, part.from) == 0, lseek(target.fd, part.from, SEEK_SET) == part.from
            else { throw BackupError.posix("Can't continue", path) }
            var offset = part.from
            while offset < part.to {
                let data = try source.read(at: offset, count: Int(min(Self.block, part.to - offset)))
                guard !data.isEmpty else { throw BackupError("\(source.path) ends too early") }
                try confirmLock()
                try target.write(data)
                offset += Int64(data.count)
                try step(Int64(data.count))
            }
            try target.sync()
        }
        Disk.syncDirectory(directory)
    }

    /// Reads a copied commit back from the share, and compares.
    private func hasArrived(from start: Location, to end: Location, cancelled: () -> Bool) throws -> Bool {
        for part in try parts(from: start, to: end) {
            let source = try File(Disk.join(waitingFolder, part.name), O_RDONLY)
            let copy = try File(Disk.join(directory, part.name), O_RDONLY)
            _ = fcntl(copy.fd, F_NOCACHE, 1)
            var offset = part.from
            while offset < part.to {
                if cancelled() { throw Cancelled() }
                let count = Int(min(Self.block, part.to - offset))
                let data = try source.read(at: offset, count: count)
                guard data.count == count, try copy.read(at: offset, count: count) == data else { return false }
                offset += Int64(count)
            }
        }
        return true
    }

    // MARK: When the share changed in the meantime

    /// Data that is damaged, or was on the share and is gone.
    private struct Lost: Error {}

    func moveWaitingAside() throws {
        let temp = movedCatalog + ".tmp"
        unlink(temp)
        unlink(movedCatalog)
        try FileManager.default.createDirectory(atPath: waitingFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try catalog.db.run("VACUUM INTO ?", [.text(temp)])
        guard rename(temp, movedCatalog) == 0 else { throw BackupError.posix("Can't write", movedCatalog) }
    }

    /// Adds the versions that were made without the drive to a backup that went on without them.
    /// What is there already is recognised, so this can be interrupted and done again.
    func mergeMoved(cancelled: () -> Bool) throws {
        let old = try Catalog(path: movedCatalog)
        let since = SQLValue.int(try old.meta("share_run") ?? 0)
        let local = DataReader(directory: waitingFolder, cipher: cipher)
        var lost = 0, lastCommit = writer!.bytesWritten

        var runs: [Int64: Int64] = [:]
        let known = Dictionary(try catalog.runs().map { ($0.started, $0.id) }, uniquingKeysWith: { $1 })
        for run in try old.runs(where: "id>?", [since]) {
            if let id = known[run.started] { runs[run.id] = id; continue }
            var new = run
            new.id = (try catalog.db.number("SELECT max(id) FROM runs") ?? 0) + 1
            new.computer = me.id
            try catalog.put(new)
            try catalog.journal?(Entry(run: new))
            runs[run.id] = new.id
        }

        let oldRoot = try old.computers().first { $0.id == me.id }?.root ?? 0
        var nodes: [Int64: Int64] = [oldRoot: me.root]
        /// A file or folder without any version would look like one above the sources, so it is
        /// only added when there is a version to go with it.
        func node(_ id: Int64, adding: Bool) throws -> Int64? {
            if let n = nodes[id] { return n }
            guard let (parent, name) = try old.db.query("SELECT parent, name FROM nodes WHERE id=?", [.int(id)], { ($0.int(0), $0.text(1)) }).first
            else { throw BackupError("The catalog of what was waiting is damaged") }
            guard let above = try node(parent, adding: adding),
                let new = try catalog.child(of: above, named: name) ?? (adding ? catalog.addNode(parent: above, name: name) : nil) else { return nil }
            nodes[id] = new
            return new
        }
        /// The same version of the same file, if it is there. The other Mac can have made it too.
        func same(_ v: VersionRow) throws -> VersionRow? {
            guard let node = try node(v.node, adding: false) else { return nil }
            let hashes = try v.chunks.map { try old.object($0).hash }
            return try catalog.versions(where: "node=? AND kind=? AND size=? AND modified=?",
                                        [.int(node), .int(Int64(v.kind.rawValue)), .int(v.size), .int(v.modified)])
                .first { try $0.link == v.link && $0.chunks.map { try catalog.object($0).hash } == hashes }
        }
        func object(_ id: Int64) throws -> Int64 {
            guard let o = try? old.object(id) else { throw Lost() }
            if let there = try catalog.objectID(hash: o.hash) { return there }
            guard let r = try? local.record(at: o.location, expecting: .object), r.header.hash == o.hash else { throw Lost() }
            return try catalog.addObject(hash: o.hash, at: writer!.append(r.header, r.payload), stored: o.stored, raw: o.raw)
        }

        for v in try old.versions(where: "created_run<=? AND ended_run>?", [since, since]) {
            if let run = runs[v.endedRun!], let there = try same(v), there.endedRun == nil { try catalog.end(version: there.id, run: run) }
        }
        for v in try old.versions(where: "created_run>? ORDER BY id", [since]) {
            if cancelled() { throw Cancelled() }
            guard let created = runs[v.createdRun] else { continue }
            let ended = v.endedRun.flatMap { runs[$0] }
            if let there = try same(v) {
                if let ended, there.endedRun == nil { try catalog.end(version: there.id, run: ended) }
                continue
            }
            var new = v
            do {
                new.chunks = try v.chunks.map(object)
                new.metadata = try v.metadata.map(object)
            } catch is Lost {
                lost += 1
                continue
            }
            new.id = 0
            new.node = try node(v.node, adding: true)!
            new.createdRun = created
            new.endedRun = ended
            if ended == nil {
                for current in try catalog.versions(where: "node=? AND ended_run IS NULL", [.int(new.node)]) { try catalog.end(version: current.id, run: created) }
            }
            try catalog.put(new)
            if writer!.bytesWritten - lastCommit >= commitBytes {
                try commit(run: nil)
                lastCommit = writer!.bytesWritten
            }
        }
        try commit(run: nil)
        if failAfterMerging { throw BackupError("Simulated crash") }
        old.db.close()
        try removeWaiting()
        if lost > 0 { warnings.append("\(lost.formatted()) \(lost == 1 ? "version that was" : "versions that were") made without the drive couldn't be added to the backup, because part of the data is gone") }
    }
}
