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
// the versions that were made here are added to that as new ones. If that isn't finished, the
// catalog is put back, and everything is as it was. The next backup with the drive starts again.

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

    /// Whether the waiting data has its own catalog, and is being merged. With a base, this Mac's
    /// catalog is still complete itself.
    var isMoved: Bool { Disk.exists(movedCatalog) && ((try? catalog.base()) ?? nil) == nil }

    /// Whether anything is only on this Mac until it is copied to the drive. Asked every five minutes,
    /// so without a folder for it, which is nearly always, nothing is opened.
    static func isWaiting(_ config: BackupConfig, _ home: Home) -> Bool {
        guard Disk.exists(home.folder(config.name) + "/waiting"), let repo = try? Repository(config, home: home) else { return false }
        return ((try? repo.catalog.base()) ?? nil) != nil || repo.isMoved
    }

    /// How much waits on this Mac to be copied to the drive.
    public func waitingBytes() throws -> Int64 { try waitingBytes(catalog) }

    private func waitingBytes(_ catalog: Catalog) throws -> Int64 {
        guard let base = try catalog.base() else { return 0 }
        let head = try catalog.head()
        let files = (try? dataFiles(in: waitingFolder)) ?? [:]
        return files.reduce(0) { sum, file in
            guard file.key >= base.end.file, file.key <= head.end.file else { return sum }
            let from = file.key == base.end.file ? base.end.offset : 0
            return sum + max(0, (file.key == head.end.file ? head.end.offset : file.value) - from)
        }
    }

    /// The same while it is being merged. Nil when it isn't, or when nothing waits.
    func bytesToMerge() throws -> Int64? { isMoved ? try waitingBytes(Catalog(path: movedCatalog)) : nil }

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
        let room = disk.free - disk.total / 10
        isDiskFull = room < left
        return max(0, min(left, room))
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

    /// Whether all that is in a commit still has its checksums. Copied with damage in it, a list
    /// would stop every other computer.
    private func isWhole(_ local: DataReader, from start: Location, to end: Location, cancelled: () -> Bool) throws -> Bool {
        for number in start.file...end.file {
            var place = Location(file: number, offset: number == start.file ? start.offset : DataFile.headerSize)
            guard let size = try? number == end.file ? end.offset - Int64(Trailer.size) : local.size(of: number) else { return false }
            while place.offset < size {
                if cancelled() { throw Cancelled() }
                let isGood = autoreleasepool {
                    guard let h = (try? local.bytes(at: place, count: RecordHeader.size)).flatMap(RecordHeader.init),
                        (try? local.record(at: place, expecting: h.type)) != nil else { return false }
                    place.offset += Int64(RecordHeader.size) + h.storedLength
                    return true
                }
                guard isGood else { return false }
            }
            guard place.offset == size else { return false }
        }
        let trailer = Location(file: end.file, offset: end.offset - Int64(Trailer.size))
        return try Trailer(local.bytes(at: trailer, count: Trailer.size), repository: info.id, at: trailer.offset) != nil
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
        func merge(_ why: String?) throws {
            if let why { log(why) }
            try moveWaitingAside()
            try loadFromShare(log: log)
        }
        let damaged = "A part of what was waiting on this Mac is damaged. Adding what is still good to the backup"
        var commits: [Catalog.Head]
        do { commits = try waitingCommits(local, after: base) } catch {
            // Files that are gone can still turn up, and then nothing is lost.
            guard (error as? BackupError)?.code != nil else { return try merge(damaged) }
            throw BackupError("What was waiting on this Mac is damaged (\(error)). To go on with what is still good, run: turnback rebuild --backup \"\(config.name)\"")
        }

        // Its place can still be written to by the computer that we took over from.
        if tookOver && newest == nil { return try merge(nil) }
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
                return try merge("The backup changed in the meantime. Adding what was waiting on this Mac to it")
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
            guard try isWhole(local, from: base.end, to: commit.end, cancelled: cancelled) else { return try merge(damaged) }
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
        dropMoved()
        try FileManager.default.createDirectory(atPath: waitingFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try catalog.db.run("VACUUM INTO ?", [.text(temp)])
        try File(temp, O_RDWR).sync()  // soon this is the only one that has everything
        guard rename(temp, movedCatalog) == 0 else { throw BackupError.posix("Can't write", movedCatalog) }
        Disk.syncDirectory(waitingFolder)
    }

    private func dropMoved() { for suffix in ["", "-wal", "-shm"] { unlink(movedCatalog + suffix) } }

    /// Undoes a merge that wasn't finished: the versions made here can be seen and restored again, and
    /// backups go on without the drive. What was merged already stays on the share, and is recognised
    /// next time. Only with the lock of this Mac.
    func putBack() throws {
        guard Disk.exists(movedCatalog) else { return }
        if try catalog.base() == nil {
            let last = try catalog.db.number("SELECT max(id) FROM versions") ?? 0
            try replaceCatalog(with: movedCatalog) {
                guard try catalog.base() != nil else { throw BackupError("The catalog of what was waiting is damaged") }
                // Older versions of TurnBackTime didn't write down which numbers they were going to use.
                try catalog.setMeta("share_version", max(last, catalog.meta("share_version") ?? 0))
            }
        }
        // The other one only goes when this one is safe, also if the power fails now.
        if let log = try? File(home.catalogPath(config.name) + "-wal", O_RDWR) { try log.sync() }
        dropMoved()
    }

    /// Adds the versions that were made without the drive to a backup that went on without them.
    /// What is there already is recognised, so this can be interrupted and done again.
    func mergeMoved(cancelled: () -> Bool) throws {
        let old = try Catalog(path: movedCatalog)
        let since = try old.meta("share_run") ?? 0
        let local = DataReader(directory: waitingFolder, cipher: cipher), copies = WaitingCopies(waitingFolder)
        var lost = 0, late = 0, bare = 0, lastCommit = writer!.bytesWritten
        // A backup of this Mac can be on the share without this Mac knowing, when it was stopped just then. What
        // that one ended can have come back since, and is no new version here, because here it never went away.
        var back: [VersionRow] = []
        if let first = try old.runs(where: "id>?", [.int(since)]).first {
            let heard = Set(try old.runs().map(\.started))
            for run in try catalog.runs(where: "computer=?", [.int(me.id)]) where run.started < first.started && !heard.contains(run.started) {
                for gone in try catalog.versions(where: "ended_run=?1 AND NOT EXISTS (SELECT 1 FROM versions n WHERE n.node=versions.node AND n.created_run>=?1)", [.int(run.id)]) {
                    for var v in try old.versions(where: "id=? AND created_run<=? AND (ended_run IS NULL OR ended_run>?)", [.int(gone.id), .int(since), .int(first.id)]) {
                        v.createdRun = first.id
                        back.append(v)
                    }
                }
            }
        }
        // Never a number that this Mac has shown for another version.
        var number = try max(old.meta("share_version") ?? 0, catalog.db.number("SELECT max(id) FROM versions") ?? 0, old.db.number("SELECT max(id) FROM versions") ?? 0)
        // Written down first: if this stops, the share can have more of them than the catalog here knows.
        try old.setMeta("share_version", number + (old.db.number("SELECT count(*) FROM versions WHERE created_run>?", [.int(since)]) ?? 0) + Int64(back.count))

        var runs: [Int64: Int64] = [:]
        // The time alone isn't enough: another computer can have started at the same moment.
        func key(_ r: RunInfo) -> [Double] { [r.started.timeIntervalSince1970, Double(r.computer ?? 1)] }
        let known = Dictionary(try catalog.runs().map { (key($0), $0) }, uniquingKeysWith: { $1 })
        for run in try old.runs() {
            var new = run
            if let there = known[key(run)] {
                runs[run.id] = there.id
                // Maybe only the first part of it was copied.
                guard run.finished > there.finished else { continue }
                (new.id, new.computer) = (there.id, there.computer)
            } else {
                guard run.id > since else { continue }
                new.id = (try catalog.db.number("SELECT max(id) FROM runs") ?? 0) + 1
                new.computer = me.id
                runs[run.id] = new.id
            }
            try catalog.put(new)
            try catalog.journal?(Entry(run: new))
        }

        let oldRoot = try old.computers().first { $0.id == me.id }?.root ?? 0
        var nodes: [Int64: Int64] = [oldRoot: me.root]
        /// A file or folder without any version would look like one above the sources, so it is
        /// only added when there is a version to go with it.
        func node(_ id: Int64, adding: Bool) throws -> Int64? {
            if let n = nodes[id] { return n }
            guard let (parent, name) = try old.db.query("SELECT parent, name FROM nodes WHERE id=?", [.int(id)], { ($0.int(0), $0.text(1)) }).first
            else { throw BackupError("The catalog of what was waiting is damaged") }
            // Exactly this name: a network drive can have another file next to it, with é written in another way.
            guard let above = try node(parent, adding: adding),
                let new = try catalog.db.number("SELECT id FROM nodes WHERE parent=? AND name=?", [.int(above), .text(name)])
                    ?? (adding ? catalog.addNode(parent: above, name: name) : nil) else { return nil }
            nodes[id] = new
            return new
        }
        /// The same version of the same file, if it is there. The same backup can have been made twice: the
        /// other Mac can have made it too, or this one, and stopped before writing that down here.
        /// Only what was there at that moment: something older with the same contents went away, and came back.
        func same(_ v: VersionRow, _ created: Int64) throws -> VersionRow? {
            guard let node = try node(v.node, adding: false),
                let there = try catalog.versions(where: "node=?1 AND (created_run=?2 OR created_run<?2 AND (ended_run IS NULL OR ended_run>?2)) ORDER BY id DESC LIMIT 1", [.int(node), .int(created)]).first
            else { return nil }
            if there.createdRun == created { return there }
            guard there.kind == v.kind, there.size == v.size, there.link == v.link else { return nil }
            return try there.chunks.map { try catalog.object($0).hash } == v.chunks.map { try old.object($0).hash } ? there : nil
        }
        func object(_ id: Int64) throws -> Int64 {
            guard let o = try? old.object(id) else { throw Lost() }
            if let there = try catalog.objectID(hash: o.hash) { return there }
            if let r = try? local.record(at: o.location, expecting: .object), r.header.hash == o.hash {
                return try catalog.addObject(hash: o.hash, at: writer!.append(r.header, r.payload), stored: o.stored, raw: o.raw)
            }
            // The share had it when that version was made, and lost it since.
            guard let (header, payload) = (try? copies?.record(o.hash)) ?? nil, (try? cipher.unpack(header, payload)) != nil else { throw Lost() }
            return try catalog.addObject(hash: o.hash, at: writer!.append(header, payload), stored: header.storedLength, raw: o.raw)
        }
        /// Ends what was there before this backup, also when it is a version that this Mac doesn't know.
        func end(_ node: Int64, _ run: Int64) throws {
            for v in try catalog.versions(where: "node=? AND ended_run IS NULL AND created_run<?", [.int(node), .int(run)]) { try catalog.end(version: v.id, run: run) }
        }

        // Only what was deleted. What was replaced is ended by the version that comes after it.
        for v in try old.versions(where: "created_run<=? AND ended_run>? AND NOT EXISTS (SELECT 1 FROM versions n WHERE n.node=versions.node AND n.created_run=versions.ended_run)", [.int(since), .int(since)]) {
            if let run = runs[v.endedRun!], let node = try node(v.node, adding: false) { try end(node, run) }
        }
        for v in try back + old.versions(where: "created_run>? ORDER BY id", [.int(since)]) {
            if cancelled() { throw Cancelled() }
            guard let created = runs[v.createdRun] else { continue }
            var new = v
            new.endedRun = v.endedRun.flatMap { runs[$0] }
            if let there = try same(v, created) {
                // Its dates and the like can have changed since.
                (new.id, new.node, new.createdRun, new.chunks) = (there.id, there.node, there.createdRun, there.chunks)
                new.endedRun = there.endedRun ?? new.endedRun
                do { new.metadata = try v.metadata.map(object) } catch is Lost { (new.metadata, new.changed) = (there.metadata, there.changed) }
                if new != there { try catalog.put(new) }
                continue
            }
            do {
                // Couldn't be added earlier, when newer ones could. After those, it would look like the newest.
                if let node = try node(v.node, adding: false),
                    try catalog.db.number("SELECT 1 FROM versions WHERE node=? AND created_run>?", [.int(node), .int(created)]) != nil {
                    try end(node, created)
                    late += 1
                    continue
                }
                new.chunks = try v.chunks.map(object)
            } catch is Lost {
                if let node = try node(v.node, adding: false) { try end(node, created) }
                lost += 1
                continue
            }
            do { new.metadata = try v.metadata.map(object) } catch is Lost {
                // The contents are still good. With this, the next backup reads the file again.
                (new.metadata, new.changed) = (nil, 0)
                bare += 1
            }
            number += 1
            new.id = number
            new.node = try node(v.node, adding: true)!
            new.createdRun = created
            try end(new.node, created)
            try catalog.put(new)
            if writer!.bytesWritten - lastCommit >= commitBytes {
                try commit(run: nil)
                lastCommit = writer!.bytesWritten
            }
        }
        try catalog.setMeta("share_version", number)  // what couldn't be added had a number as well
        try commit(run: nil)
        if failAfterMerging { throw BackupError("Simulated crash") }
        old.db.close()
        dropMoved()  // first, because without the rest it is worth nothing
        try removeWaiting()
        if bare > 0 { warnings.append("\(bare.formatted()) \(bare == 1 ? "version that was made without the drive was added without its" : "versions that were made without the drive were added without their") attributes, because those are damaged") }
        if late > 0 { warnings.append("\(late.formatted()) \(late == 1 ? "version that was" : "versions that were") made without the drive \(late == 1 ? "isn't" : "aren't") in the backup, but newer ones of the same files are. An earlier attempt couldn't add \(late == 1 ? "it" : "them"), or a cleanup removed \(late == 1 ? "it" : "them") since") }
        if lost > 0 { warnings.append("\(lost.formatted()) \(lost == 1 ? "version that was" : "versions that were") made without the drive couldn't be added to the backup, because part of the data is gone") }
    }
}
