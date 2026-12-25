import Foundation

extension Repository {
    /// What `verify` found.
    struct Damage {
        /// What is wrong with the lists, if anything is.
        var lists: String?
        /// By what it should be, because the catalog can change before it is repaired.
        var objects: [(hash: Data, problem: String)] = []
        var repaired = 0

        var problems: [String] { (lists.map { [$0] } ?? []) + objects.map(\.problem) }
    }

    /// Where this Mac may still have something that is damaged in the backup.
    private struct Origin: Hashable {
        var node: Int64
        /// Which piece of the file. Nil for its attributes and access list.
        var piece: Int64?
    }

    /// Stores what is damaged again, from files that are still the same on this Mac. Their contents
    /// have to match exactly, so it doesn't matter what else happened to them.
    ///
    /// Nothing in the backup is overwritten: the new copy goes to the end like everything else, and
    /// is read back before the catalog says where it is. A later cleanup removes the damaged one.
    ///
    /// Damaged lists are replaced by a complete new one, because this Mac's catalog has all of them.
    func repair(_ damage: inout Damage, log: (String) -> Void) throws {
        defer { endWriting() }
        try waitAndBeginWriting(log: log)
        warnings.forEach(log)
        Backup.leaveCloudFilesAlone()
        var renewsLists = false
        if damage.lists != nil {
            do { _ = try checkLists(reader); damage.lists = nil } catch { renewsLists = true }
        }

        // The backup wasn't locked while it was checked, so look again. This also leaves out what
        // only couldn't be read for a moment.
        let again = reader
        var broken: [Catalog.Object] = [], hashes: Set<Data> = []
        for (hash, problem) in damage.objects {
            guard let id = try catalog.objectID(hash: hash) else { continue }  // nothing uses it any more
            let o = try catalog.object(id)
            if autoreleasepool(invoking: { (try? again.record(at: o.location, expecting: .object))?.header.hash == hash }) {
                log("\(problem), but it could be read now")
                continue
            }
            broken.append(o)
            hashes.insert(hash)
        }
        damage.objects.removeAll { !hashes.contains($0.hash) }

        var fresh: [(object: Catalog.Object, location: Location, stored: Int64)] = []
        var bytes: Int64 = 0, isChanged = false
        func save() throws {
            guard !fresh.isEmpty || renewsLists else { return }
            try writer!.flush()
            let check = reader
            for f in fresh {
                try autoreleasepool {
                    guard try check.record(at: f.location, expecting: .object).header.hash == f.object.hash else { throw BackupError("The new copy in \(DataFile.name(f.location.file)) isn't right") }
                }
                try catalog.moveObject(f.object, to: f.location, stored: f.stored)
            }
            try commit(run: nil, full: renewsLists)
            // Only now is it true.
            let done = Set(fresh.map(\.object.hash))
            damage.objects.removeAll { done.contains($0.hash) }
            damage.repaired += fresh.count + (renewsLists ? 1 : 0)
            if renewsLists { damage.lists = nil }
            fresh.removeAll()
            (bytes, renewsLists, isChanged) = (0, false, true)
        }

        let origins = try origins(of: Set(broken.map(\.id)))
        for o in broken {
            try autoreleasepool {
                guard let content = contents(of: o, from: origins[o.id] ?? []) else { return }
                let (header, payload) = try cipher.pack(.object, content, hash: o.hash)
                fresh.append((o, try writer!.append(header, payload), header.storedLength))
                bytes += header.storedLength
            }
            if bytes >= commitBytes { try save() }
        }
        try save()
        if isChanged {
            let told = warnings.count
            finishWriting()
            warnings.dropFirst(told).forEach(log)
        }
    }

    /// Checking can have taken hours, and would have to be done again. So while a backup is running, here
    /// or on another computer, this waits for it instead of giving up.
    private func waitAndBeginWriting(log: (String) -> Void) throws {
        var isWaiting = false
        while true {
            do { return try beginWriting(log: log) } catch where error is Busy || error is BusyHere {
                // When it is another computer, we have the lock of this Mac. Others here need it meanwhile.
                endWriting()
                if !isWaiting { log("\(error). Repairing starts when that is done") }
                isWaiting = true
                Thread.sleep(forTimeInterval: repairWait)
            }
        }
    }

    /// The files of this Mac that have these in any version, the current ones first. An older version
    /// can help too, when somebody put it back since the last backup.
    private func origins(of objects: Set<Int64>) throws -> [Int64: [Origin]] {
        guard !objects.isEmpty else { return [:] }
        var current: [Int64: [Origin]] = [:], older: [Int64: [Origin]] = [:], seen: [Int64: Set<Origin>] = [:]
        func add(_ object: Int64, _ origin: Origin, isCurrent: Bool) {
            guard objects.contains(object) else { return }
            if isCurrent { current[object, default: []].append(origin) } else { older[object, default: []].append(origin) }
        }
        // Once through everything, which is quicker than looking for each of them when there are many.
        try catalog.db.query("""
            SELECT c.object, v.node, c.seq, v.ended_run IS NULL FROM chunks c JOIN versions v ON v.id=c.version
            JOIN runs r ON r.id=v.created_run WHERE r.computer=?
            """, [.int(me.id)]) { add($0.int(0), Origin(node: $0.int(1), piece: $0.int(2)), isCurrent: $0.int(3) == 1) }
        try catalog.db.query("""
            SELECT v.metadata, v.node, v.ended_run IS NULL FROM versions v JOIN runs r ON r.id=v.created_run
            WHERE v.metadata IS NOT NULL AND r.computer=?
            """, [.int(me.id)]) { add($0.int(0), Origin(node: $0.int(1)), isCurrent: $0.int(2) == 1) }
        return current.merging(older) { $0 + $1 }.reduce(into: [:]) { result, item in
            result[item.key] = item.value.filter { seen[item.key, default: []].insert($0).inserted }
        }
    }

    /// Nil when none of these files has it any more.
    private func contents(of o: Catalog.Object, from origins: [Origin]) -> Data? {
        for origin in origins {
            guard let path = try? path(of: origin.node) else { continue }
            let content: Data?
            if let piece = origin.piece {
                content = try? File(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK).read(at: piece * Int64(Backup.chunkSize), count: min(Int(o.raw), Backup.chunkSize))
            } else {
                content = try? Backup.readMetadata(path)
            }
            if let content, cipher.hash(content) == o.hash { return content }
        }
        return nil
    }
}
