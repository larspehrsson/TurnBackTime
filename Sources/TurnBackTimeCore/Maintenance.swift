import Foundation

public struct VerifyReport {
    public var checked = 0
    public var bytes: Int64 = 0
    /// What is damaged, without what was repaired.
    public var problems: [String] = []
    /// Files with at least one version that can't be fully restored.
    public var affected: [String] = []
    /// How many problems were there, and aren't any more.
    public var repaired = 0
    /// Why repairing stopped before everything was tried. What was repaired until then stays so.
    public var repairError: String?
}

public struct CleanupReport {
    public var expiredVersions: Int64 = 0
    /// How many files a purge deletes, and how many bytes in the backup only they used.
    public var purgedFiles: Int64 = 0
    public var purgedBytes: Int64 = 0
    public var rewrittenFiles = 0
    public var bytesBefore: Int64 = 0
    public var bytesAfter: Int64 = 0
    public var problems: [String] = []
    /// What is good to know, but nothing is wrong with what is stored.
    public var warnings: [String] = []
}

extension Repository {
    /// Reads stored data back and compares it with its checksums. `percent` below 100 checks
    /// a random part. With `repairing`, what is damaged is stored again if this Mac still has it.
    public func verify(percent: Double = 100, repairing: Bool = false, log: (String) -> Void = { _ in },
                       progress: (VerifyReport) -> Void = { _ in }) throws -> VerifyReport {
        let reading = keepFromCleanup()
        defer { withExtendedLifetime(reading) {} }
        try openShare()
        var report = VerifyReport(), damage = Damage()
        do { _ = try followTheShare() } catch { damage.lists = "Lists: \(error)" }
        let reader = try FollowingReader(self)
        try reader.reading { _ in try synchronizeCheck() }
        do { _ = try reader.reading(checkLists) } catch let error as BehindTheShare { throw error } catch {
            if wentAway(error) { throw error }
            damage.lists = damage.lists ?? "Lists: \(error)"
        }
        report.problems = damage.problems

        let ids = try catalog.db.query("SELECT id FROM objects ORDER BY file, offset") { $0.int(0) }
        for id in ids where percent >= 100 || Double.random(in: 0..<100) < percent {
            try autoreleasepool {
                var found: Catalog.Object?
                do {
                    try reader.reading { reader in
                        found = try catalog.object(ifThere: id)
                        guard let o = found else { return }
                        let r = try reader.record(at: o.location, expecting: .object)
                        guard r.header.hash == o.hash else { throw BackupError("Unexpected data in \(DataFile.name(o.location.file)) at \(o.location.offset)") }
                    }
                } catch let error as BackupError {
                    // Without the drive nothing can be read, which says nothing about what is on it.
                    guard let o = found, !wentAway(error) else { throw error }
                    report.problems.append("\(error)")
                    damage.objects.append((o.hash, "\(error)"))
                }
                guard let o = found else { return }  // a cleanup on another computer removed it
                report.checked += 1
                report.bytes += o.stored
                progress(report)
            }
        }
        if repairing, !damage.problems.isEmpty {
            do { try repair(&damage, log: log) } catch { report.repairError = "\(error)" }
            report.repaired = damage.repaired
            report.problems = damage.problems
        }
        var nodes: Set<Int64> = []
        for (hash, _) in damage.objects {
            guard let id = try catalog.objectID(hash: hash) else { continue }
            nodes.formUnion(try catalog.db.query("""
                SELECT v.node FROM versions v WHERE v.metadata=?1 OR v.id IN (SELECT version FROM chunks WHERE object=?1)
                """, [.int(id)]) { $0.int(0) })
        }
        report.affected = try nodes.map(place).sorted()
        return report
    }

    private func synchronizeCheck() throws {
        if try isBehind() { throw BehindTheShare() }
        let head = try catalog.base() ?? catalog.head()  // what waits here is checked here
        guard head.sequence > 0 else { throw BackupError("Nothing has been backed up yet") }
        guard let size = try dataFiles()[head.end.file], size >= head.end.offset else {
            throw BackupError("The newest data on the share is missing")
        }
    }

    /// The path, with the computer in front of it when there are several.
    private func place(of node: Int64) throws -> String {
        let path = try path(of: node), all = try catalog.computers()
        guard all.count > 1, let computer = try catalog.db.number("SELECT r.computer FROM versions v JOIN runs r ON r.id=v.created_run WHERE v.node=? LIMIT 1", [.int(node)]) else { return path }
        return "\(all.first { $0.id == computer }?.name ?? "?"): \(path)"
    }

    func path(of node: Int64) throws -> String {
        var parts: [String] = []
        var next = node
        while next != 0, let row = try catalog.db.query("SELECT parent, name FROM nodes WHERE id=?", [.int(next)], { ($0.int(0), $0.text(1)) }).first,
            row.0 != Catalog.aboveRoots {
            parts.append(row.1)
            next = row.0
        }
        return "/" + parts.reversed().joined(separator: "/")
    }

    /// Forgets versions that no longer need to be kept, by the settings of the computer they are
    /// from, then rewrites data files that are mostly unused. `minimumWaste` avoids rewriting
    /// files to gain next to nothing. `removing` deletes everything of one computer. `purging`
    /// deletes one file or folder of this Mac that is already deleted, and no other versions.
    ///
    /// When it is `cancelled`, nothing is deleted. Apart from `removing` and `purging`,
    /// every attempt is added to the log.
    public func cleanup(dryRun: Bool = false, removing: Computer? = nil, purging: String? = nil, minimumWaste: Int64 = 16 << 20, now: Date = Date(),
                        log: (String) -> Void = { _ in }, cancelled: () -> Bool = { false }, cause: () -> Activity.Cause? = { nil }) throws -> CleanupReport {
        func work() throws -> CleanupReport {
            try cleanUp(dryRun: dryRun, removing: removing, purging: purging, minimumWaste: minimumWaste, now: now, log: log, cancelled: cancelled)
        }
        if dryRun || removing != nil || purging != nil { return try work() }
        var activity = Activity(started: Date(), finished: Date())
        activity.cleanup = .init()
        defer {
            activity.finished = Date()
            // On a schedule, this is tried every five minutes.
            if activity.cause != .busy { home.add(activity, to: config.name) }
        }
        do {
            let report = try work()
            activity.cleanup = .init(versions: report.expiredVersions, freed: max(0, report.bytesBefore - report.bytesAfter))
            activity.warnings = report.problems + report.warnings
            return report
        } catch let problem {
            let error = explainingFull(problem)
            activity.warnings = warnings
            activity.error = "\(error)"
            activity.cancelled = error is Cancelled
            if activity.cancelled { activity.cause = cause() ?? .stopped }
            if error is Busy || error is BusyHere { activity.cause = .busy }
            throw error
        }
    }

    private func cleanUp(dryRun: Bool, removing: Computer?, purging: String?, minimumWaste: Int64, now: Date,
                         log: (String) -> Void, cancelled: () -> Bool) throws -> CleanupReport {
        var report = CleanupReport()
        if !dryRun, isBeingRead() { throw Busy(description: "Files of “\(config.name)” are being restored or checked on this Mac. Clean up when that is done") }
        let awake = dryRun ? nil : ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "Cleaning up")
        defer { awake.map(ProcessInfo.processInfo.endActivity) }
        defer { endWriting() }
        if dryRun { try openShare(); me = try currentPlace() ?? me; try catalog.db.script("BEGIN IMMEDIATE") } else { try beginWriting(log: log, cancelled: cancelled) }
        defer { if dryRun { try? catalog.db.script("ROLLBACK") } }
        report.problems = warnings
        // Only now that we have the lock: until then, it can be about another process.
        if !dryRun { home.setRunning(Running(process: getpid(), started: Date(), cleaning: true), config.name) }
        defer { if !dryRun { home.setRunning(nil, config.name) } }

        if let purging { try purge(purging, &report) } else {
            if !dryRun { try checkClock() }
            let all = try catalog.computers()
            for computer in all.isEmpty ? [me] : all where computer.id != removing?.id { try expire(computer, now: now, &report) }
        }
        if let removing { try remove(removing, &report) }
        let stored = try purging == nil ? 0 : catalog.db.number("SELECT sum(stored) FROM objects") ?? 0
        try forgetUnused()
        if purging != nil { report.purgedBytes = try stored - (catalog.db.number("SELECT sum(stored) FROM objects") ?? 0) }
        let files = try dataFiles()
        report.bytesBefore = files.values.reduce(0, +)
        report.bytesAfter = report.bytesBefore
        var live: [Int: Int64] = [:]
        try catalog.db.query("SELECT file, sum(stored+\(RecordHeader.size)) FROM objects GROUP BY file") { live[Int($0.int(0))] = $0.int(1) }
        let wasteful = files.filter { number, size in
            let waste = size - (live[number] ?? 0)
            return waste >= minimumWaste && waste > size / 2
        }.keys.sorted()
        if dryRun {
            report.rewrittenFiles = wasteful.count
            report.bytesAfter -= wasteful.reduce(0) { $0 + files[$1]! - (live[$1] ?? 0) }
            return report
        }
        guard removing != nil || purging != nil || report.expiredVersions > 0 || !wasteful.isEmpty else { return report }

        // New data must never go into a file that is about to be deleted.
        if !wasteful.isEmpty { try writer!.startNewFile() }
        let reader = self.reader
        for number in wasteful {
            log("Rewriting \(DataFile.name(number))")
            do {
                try move(from: number, reader, cancelled)
                report.rewrittenFiles += 1
            } catch let error as BackupError where error.code == nil {
                // Damaged. Keep the file: what is still good in it stays usable.
                report.problems.append("\(error). \(DataFile.name(number)) is kept as it is")
            }
        }
        if cancelled() { throw Cancelled() }
        let firstNew = try commit(run: nil, full: true)

        // Only now does nothing refer to the old files any more.
        let used = Set(try catalog.db.query("SELECT DISTINCT file FROM objects") { Int($0.int(0)) })
        for number in files.keys where number < firstNew && !used.contains(number) {
            let path = Disk.join(directory, DataFile.name(number))
            do { try Disk.discard(path) } catch where !Disk.exists(path) && ((try? Disk.status(path + ".tmp"))?.st_size ?? 0) == 0 {
                // Another computer still has it open, or was quicker. It takes no space, and a later cleanup can delete it.
            } catch { report.problems.append("\(error)") }
        }
        for name in (try? Disk.list(directory)) ?? [] where name.hasSuffix(".tmp") && DataFile.number(String(name.dropLast(4))) != nil {
            try? Disk.remove(Disk.join(directory, name))
        }
        report.bytesAfter = try dataFiles().values.reduce(0, +)
        let told = warnings.count
        finishWriting(forceCatalogCopy: true)
        report.warnings += warnings.dropFirst(told)
        return report
    }

    private func remove(_ computer: Computer, _ report: inout CleanupReport) throws {
        try catalog.db.run("DELETE FROM versions WHERE created_run IN (SELECT id FROM runs WHERE computer=?)", [.int(computer.id)])
        report.expiredVersions += catalog.db.changes
        try catalog.db.run("DELETE FROM runs WHERE computer=?", [.int(computer.id)])
        try catalog.db.run("DELETE FROM computers WHERE id=?", [.int(computer.id)])
        if computer.root != 0 { try catalog.db.run("DELETE FROM nodes WHERE id=?", [.int(computer.root)]) }
        // Folders without versions, above its sources, would otherwise stay.
        try catalog.db.run("""
            WITH RECURSIVE tree(id) AS (SELECT id FROM nodes WHERE parent=?1 UNION ALL SELECT n.id FROM nodes n JOIN tree t ON n.parent=t.id)
            DELETE FROM nodes WHERE id IN tree
            """, [.int(computer.root)])
    }

    /// Only what is deleted: anything else would be back with the next backup.
    private func purge(_ path: String, _ report: inout CleanupReport) throws {
        guard viewing == nil || viewing == me.id else { throw BackupError("Only files of this Mac can be deleted from the backup here") }
        let node = try find(path).node, db = catalog.db
        let tree = "WITH RECURSIVE tree(id) AS (SELECT ?1 UNION ALL SELECT n.id FROM nodes n JOIN tree t ON n.parent=t.id)"
        guard node != me.root, try db.number("\(tree) SELECT count(*) FROM versions WHERE node IN tree AND ended_run IS NULL", [.int(node)]) == 0 else {
            throw BackupError("\(path) isn't deleted, or not everything in it. Only what is no longer on this Mac can be deleted from the backup")
        }
        report.purgedFiles = try db.number("\(tree) SELECT count(DISTINCT node) FROM versions WHERE node IN tree AND kind<>2", [.int(node)]) ?? 0
        report.expiredVersions = try db.number("\(tree) SELECT count(*) FROM versions WHERE node IN tree AND kind<>2", [.int(node)]) ?? 0
        try db.run("\(tree) DELETE FROM versions WHERE node IN tree", [.int(node)])
    }

    /// With a clock that is ahead, everything looks old enough to delete. So this compares it with the
    /// clock of the drive. When that is the wrong one, cleaning up goes on: then nothing in the backup is
    /// as old as the drive says it is now, or this Mac made backups all through the time in between.
    /// A clock that jumped leaves a gap there, also when the newest backup has the wrong date too.
    private func checkClock() throws {
        let now = Date() + Self.clockAheadForTests, day = 86400.0
        guard let drive = timeOnTheDrive(), now > drive + day else { return }
        let runs = try catalog.runs(), limit = drive + day
        if !runs.contains(where: { $0.finished <= limit }) { return }
        let mine = runs.filter { $0.computer == me.id && $0.finished <= now }.map(\.finished).sorted()
        if let before = mine.last(where: { $0 <= limit }), mine.last! > limit {
            let times = [before] + mine.filter { $0 > limit } + [now]
            if zip(times, times.dropFirst()).allSatisfy({ $1.timeIntervalSince($0) < now.timeIntervalSince(drive) / 2 }) { return }
        }
        func text(_ date: Date) -> String { date.formatted(date: .long, time: .shortened) }
        throw BackupError("""
            Nothing was deleted. This Mac says that it is \(text(now)), and the drive says \(text(drive)). With the wrong date, \
            versions would be deleted too early. Check the clocks of both
            """)
    }

    private func expire(_ computer: Computer, now: Date, _ report: inout CleanupReport) throws {
        let config = computer.id == me.id ? config : computer.config
        let day = 86400.0
        let replaced = String(now.timeIntervalSince1970 - Double(config.keepDays) * day)
        let deleted = String(config.keepDeletedDays == 0 ? -1 : now.timeIntervalSince1970 - Double(config.keepDeletedDays) * day)
        let db = catalog.db
        // A backup that was made while the clock was behind isn't older than the ones before it. Unless
        // those are from while it was ahead, and still in the future.
        try db.run("""
            DELETE FROM versions WHERE id IN (
                WITH times AS (
                    SELECT id, max(finished, coalesce(max(CASE WHEN finished<=CAST(?5 AS REAL) THEN finished END) OVER (PARTITION BY computer ORDER BY id), 0)) AS finished
                    FROM runs),
                ranked AS (
                    SELECT id, kind, ended_run, row_number() OVER (PARTITION BY node ORDER BY id DESC) AS rank,
                        max(ended_run IS NULL) OVER (PARTITION BY node) AS alive, max(ended_run) OVER (PARTITION BY node) AS last_end
                    FROM versions WHERE created_run IN (SELECT id FROM runs WHERE computer=?4))
                SELECT r.id FROM ranked r LEFT JOIN times l ON l.id=last_end LEFT JOIN times e ON e.id=ended_run WHERE ended_run IS NOT NULL AND (
                    (NOT alive AND l.finished < CAST(?1 AS REAL))
                    OR (kind<>2 AND rank>?2 AND e.finished < CAST(?3 AS REAL))))
            """, [.text(deleted), .int(Int64(config.keepVersions)), .text(replaced), .int(computer.id), .text(String(now.timeIntervalSince1970))])
        report.expiredVersions += db.changes
    }

    private func forgetUnused() throws {
        let db = catalog.db
        try db.run("DELETE FROM chunks WHERE version NOT IN (SELECT id FROM versions)")
        try db.run("DELETE FROM objects WHERE id NOT IN (SELECT object FROM chunks UNION SELECT metadata FROM versions WHERE metadata IS NOT NULL)")
        repeat {
            try db.run("DELETE FROM nodes WHERE id NOT IN (SELECT node FROM versions) AND id NOT IN (SELECT parent FROM nodes) AND parent<>\(Catalog.aboveRoots)")
        } while db.changes > 0
    }

    /// Copies everything still needed out of a data file, and checks the copies before
    /// pointing the catalog at them.
    private func move(from number: Int, _ reader: DataReader, _ cancelled: () -> Bool) throws {
        let objects = try catalog.db.query("SELECT id,hash,file,offset,stored,raw FROM objects WHERE file=? ORDER BY offset",
                                           [.int(Int64(number))], Catalog.object)
        var moved: [(Catalog.Object, Location)] = []
        for o in objects {
            if cancelled() { throw Cancelled() }
            try autoreleasepool {
                let r = try reader.record(at: o.location, expecting: .object)
                guard r.header.hash == o.hash else { throw BackupError("Unexpected data in \(DataFile.name(number)) at \(o.location.offset)") }
                moved.append((o, try writer!.append(r.header, r.payload)))
            }
        }
        try writer!.flush()
        let check = self.reader
        for (o, location) in moved {
            try autoreleasepool {
                guard try check.record(at: location, expecting: .object).header.hash == o.hash else { throw BackupError("The copy of \(DataFile.name(number)) isn't right") }
            }
        }
        for (o, location) in moved {
            try catalog.db.run("UPDATE objects SET file=?, offset=? WHERE id=?", [.int(Int64(location.file)), .int(location.offset), .int(o.id)])
        }
    }
}
