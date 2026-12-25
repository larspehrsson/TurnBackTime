import XCTest
@testable import TurnBackTimeCore

/// Adding what was made without the drive to a backup that another computer changed meanwhile.
final class MergeTests: XCTestCase {
    typealias Machine = SharingTests.Machine

    /// Two computers in one backup, each with a file "f".
    private func pair() throws -> (Sandbox, Machine, Machine) {
        let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
        try a.write("f", "one"); try b.write("f", "of b")
        try a.create(); try a.backup(); try b.join(); try b.backup(); try a.backup()
        return (s, a, b)
    }

    /// The contents of all versions of a file, oldest first, with a star after the current one.
    private func texts(_ m: Machine, _ name: String = "f") throws -> [String] {
        let r = try m.open()
        try r.openForReading(onlyWaiting: false)
        return try r.catalog.versions(where: "node=? ORDER BY id", [.int(r.find(m.source + "/" + name).node)]).map { v in
            String(decoding: try v.chunks.reduce(Data()) { try $0 + r.reader.contents(of: r.catalog.object($1)) }, as: UTF8.self) + (v.endedRun == nil ? "*" : "")
        }
    }

    private func read(_ m: Machine, _ name: String = "f", _ selection: Restore.Selection = .latest) throws -> String {
        let to = m.root + "/read-" + UUID().uuidString
        let r = try Restore.run(m.open(), path: m.source + "/" + name, selection: selection, to: to)
        XCTAssertEqual(r.failures + r.notes, [])
        return try String(contentsOfFile: to + "/" + name, encoding: .utf8)
    }

    private func lastRun(_ m: Machine) throws -> Date { try XCTUnwrap(m.home.activities("Test").last?.run).started }

    /// The names in the folder as it was after that backup.
    private func names(_ m: Machine, _ started: Date) throws -> [String] {
        let r = try m.open(), to = m.root + "/names-" + UUID().uuidString
        let run = try XCTUnwrap(r.catalog.runs().first { $0.started == started })
        XCTAssertEqual(try Restore.run(r, path: m.source, selection: .run(run.id), to: to).failures, [])
        return try Disk.list(to + "/" + (m.source as NSString).lastPathComponent)
    }

    private func touch(_ m: Machine, _ name: String) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: m.source + "/" + name)
    }

    /// Two computers can start a backup at the same moment. That doesn't make it the same backup.
    func testStartedAtTheSameMoment() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        try a.write("f", "two"); try a.backup()
        a.isAway = false
        try b.write("f", "b again"); try b.backup()
        let started = try lastRun(b).timeIntervalSince1970
        try a.open().catalog.db.run("UPDATE runs SET started=? WHERE id=(SELECT max(id) FROM runs)", [.text(String(started))])
        try a.write("f", "three"); try a.backup()
        XCTAssertEqual(try texts(a), ["one", "two", "three*"])

        let r = try a.open(), me = r.me.id
        XCTAssertEqual(try r.catalog.runs().filter { $0.started.timeIntervalSince1970 == started }.count, 2)
        XCTAssertEqual(try r.catalog.db.number("SELECT count(*) FROM versions v JOIN runs r ON r.id=v.created_run WHERE r.computer=? AND v.kind=\(FileKind.file.rawValue)", [.int(me)]), 3)
        try b.open().leave()
        try a.backup()
        XCTAssertEqual(try texts(a), ["one", "two", "three*"])
    }

    /// Backups made without the drive get other numbers in the backup than they have in the log.
    func testLogHasEveryBackupOnce() throws {
        let (s, a, b) = try pair()
        s.unplug()
        for text in ["two", "three"] { try a.write("f", text); try a.backup() }
        s.plugIn()
        try b.write("f", "of b again"); try b.backup()
        try a.backup()
        let log = try a.open().activity()
        XCTAssertEqual(log.count, try a.open().completeRuns().count)
        XCTAssertEqual(log.map { $0.offline == true }, [false, true, true, false, false])
    }

    // MARK: Interrupted

    /// The drive goes away again before everything is added. Without it, all goes on as before that.
    func testAwayAgain() throws {
        for step in 0..<5 {
            let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
            a.isAway = true
            try a.write("f", "two"); try a.write("big", random(1_000_000)); try a.backup()
            try a.write("f", "three"); try a.backup()
            let waiting = try a.open().waitingBytes(), numbers = try a.open().versions(of: a.source + "/f").map(\.id)
            try b.write("f", "b again"); try b.backup()
            a.isAway = false

            let repo = try a.open()
            repo.commitBytes = 300_000  // so that a part is on the share already
            switch step {
            case 0: repo.failAfterBytes = 100_000
            case 1: repo.failAfterBytes = 900_000
            case 2: repo.failBeforeLocalCommit = true
            case 3: repo.failAfterMerging = true
            default: break
            }
            XCTAssertThrowsError(try Backup.run(repo, cancelled: { step == 4 && repo.isMoved }), "step \(step)")
            a.isAway = true
            XCTAssertEqual(try a.open().summary().waiting, waiting, "step \(step)")
            XCTAssertNotNil(try a.open().summary().waitingSince)
            XCTAssertFalse(try Disk.exists(a.open().waitingFolder + "/catalog"))
            XCTAssertEqual(try a.open().versions(of: a.source + "/f").map(\.id), numbers)
            XCTAssertEqual(try read(a), "three")
            XCTAssertEqual(try read(a, "f", .version(numbers[1])), "two")
            try a.write("f", "four")
            XCTAssertTrue(try a.backup().offline)
            XCTAssertEqual(try read(a), "four")

            a.isAway = false
            try b.backup()
            XCTAssertEqual(try a.backup().warnings, [])
            XCTAssertEqual(try texts(a), ["one", "two", "three", "four*"], "step \(step)")
            XCTAssertEqual(try a.open().waitingBytes(), 0)
            XCTAssertFalse(try Disk.exists(a.open().waitingFolder))
            for m in [a, b] { XCTAssertEqual(try m.open().verify().problems, []); try m.assertRestores() }
        }
    }

    /// The last backup arrived, but this Mac was stopped before it wrote that down. A folder that was gone in that
    /// backup, and came back without the drive, isn't new to this Mac. Nor is a file that is exactly the same.
    func testBackAfterABackupItDoesNotKnow() throws {
        for (byCleanup, isDeletedAgain, isInterrupted) in [(false, false, false), (true, false, false), (true, true, false), (true, false, true), (false, true, true)] {
            let label = "cleanup \(byCleanup), deleted again \(isDeletedAgain), interrupted \(isInterrupted)"
            let (s, a, _) = try pair(); defer { withExtendedLifetime(s) {} }
            for name in ["d/x", "d/e/y"] { try a.write(name, "old " + name) }
            try a.backup()
            try FileManager.default.moveItem(atPath: a.source + "/d", toPath: a.root + "/d")
            let repo = try a.open()
            repo.failBeforeLocalCommit = true
            XCTAssertThrowsError(try Backup.run(repo))

            a.isAway = true
            try FileManager.default.moveItem(atPath: a.root + "/d", toPath: a.source + "/d")
            try a.write("d/x", "new"); try a.write("new", random(500_000))
            try a.backup()
            let before = try lastRun(a)
            if isDeletedAgain { try a.delete("d"); try a.backup() }
            a.isAway = false
            if isInterrupted {
                let repo = try a.open()
                (repo.commitBytes, repo.failAfterMerging) = (1000, true)
                XCTAssertThrowsError(try Backup.run(repo))
            }
            if byCleanup { _ = try a.open().cleanup() } else { try a.backup() }

            XCTAssertEqual(try names(a, before), ["d", "f", "new"], label)
            let now = a.root + "/now"
            XCTAssertEqual(try Restore.run(a.open(), path: a.source, to: now).failures, [], label)
            XCTAssertEqual(try Disk.list(now + "/files-a"), isDeletedAgain ? ["f", "new"] : ["d", "f", "new"], label)
            if !isDeletedAgain { XCTAssertEqual(try String(contentsOfFile: now + "/files-a/d/x", encoding: .utf8), "new", label) }
            XCTAssertEqual(try texts(a, "d/x"), ["old d/x", isDeletedAgain ? "new" : "new*"], label)
            let to = a.root + "/then", run = try XCTUnwrap(a.open().catalog.runs().first { $0.started == before }).id
            XCTAssertEqual(try Restore.run(a.open(), path: a.source + "/d", selection: .run(run), to: to).failures, [], label)
            XCTAssertEqual(try String(contentsOfFile: to + "/d/x", encoding: .utf8), "new", label)
            XCTAssertEqual(try String(contentsOfFile: to + "/d/e/y", encoding: .utf8), "old d/e/y", label)
            XCTAssertEqual(try a.open().verify().problems, [], label)
        }
    }

    /// What another computer cleaned up between two attempts, by the rules of this one, isn't lost.
    func testCleanedUpBetweenTwoAttempts() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        var config = try a.open().config
        (config.keepVersions, config.keepDays) = (1, 0)
        try a.home.save(config)
        try a.backup()
        a.isAway = true
        for text in ["two", "three", "four"] { try a.write("f", Data(text.utf8) + random(400_000)); try a.backup() }
        try b.write("f", "b again"); try b.backup()
        a.isAway = false

        let repo = try a.open()
        repo.commitBytes = 300_000
        repo.failAfterBytes = 1_100_000
        XCTAssertThrowsError(try Backup.run(repo))
        try b.backup()
        XCTAssertEqual(try b.open().cleanup(minimumWaste: 0, now: Date() + 86400).expiredVersions, 2)
        let report = try a.backup()
        XCTAssertEqual(report.warnings, ["1 version that was made without the drive isn't in the backup, but newer ones of the same files are. An earlier attempt couldn't add it, or a cleanup removed it since"])
        XCTAssertEqual(try texts(a).last?.hasSuffix("*"), true)
        for m in [a, b] { XCTAssertEqual(try m.open().verify().problems, []); try m.assertRestores() }
    }

    /// The process is killed, at every moment that there is. Whatever looks at the backup next puts it right.
    func testCrash() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        try a.write("f", "two"); try a.write("big", random(700_000)); try a.backup()
        try a.write("f", "three"); try a.backup()
        let waiting = try a.open().waitingBytes()
        try b.write("f", "b again"); try b.backup()
        a.isAway = false

        // What the disks have at each moment. The rest of the backup goes on, and is thrown away.
        var count = 0, moved = 0
        func pass() {
            count += 1
            for what in ["a", "share"] { XCTAssertNoThrow(try FileManager.default.copyItem(atPath: s.root + "/" + what, toPath: s.root + "/\(what)-\(count)")) }
        }
        let repo = try a.open()
        repo.commitBytes = 300_000
        repo.lookedAtLock = pass
        _ = try Backup.run(repo, log: { _ in pass() }, cancelled: { pass(); return false })
        XCTAssertGreaterThan(count, 15)
        for i in 1...count {
            for what in ["a", "share"] {
                try FileManager.default.removeItem(atPath: s.root + "/" + what)
                try FileManager.default.moveItem(atPath: s.root + "/\(what)-\(i)", toPath: s.root + "/" + what)
            }
            let isCopied = try Catalog(path: a.home.catalogPath("Test")).base() == nil && !Disk.exists(a.home.folder("Test") + "/waiting")
            if Disk.exists(a.home.folder("Test") + "/waiting/catalog") { moved += 1 }
            a.isAway = true
            XCTAssertEqual(try a.open().summary().waiting, isCopied ? 0 : waiting, "moment \(i)")
            XCTAssertEqual(try a.open().versions(of: a.source + "/f").count, 3, "moment \(i)")
            if !isCopied { XCTAssertEqual(try read(a), "three", "moment \(i)") }
            XCTAssertTrue(try a.backup().offline)
            a.isAway = false
            XCTAssertEqual(try a.backup().warnings, [])
            XCTAssertEqual(try texts(a), ["one", "two", "three*"], "moment \(i)")
            XCTAssertFalse(try Disk.exists(a.open().waitingFolder))
            XCTAssertEqual(try a.open().verify().problems, [], "moment \(i)")
        }
        XCTAssertGreaterThan(moved, 5)
    }

    /// Crashed just after putting the catalog back, or just before clearing it: then both have everything.
    func testCrashWithBothCatalogs() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        try a.write("f", "two"); try a.backup()
        let repo = try a.open()
        try repo.moveWaitingAside()
        try a.write("f", "three")
        XCTAssertTrue(try a.backup().offline)
        XCTAssertFalse(Disk.exists(repo.waitingFolder + "/catalog"), "an old one must never be put back")
        try b.write("f", "b again"); try b.backup()
        a.isAway = false
        try a.backup()
        XCTAssertEqual(try texts(a), ["one", "two", "three*"])
    }

    /// While it is at work, others look at the backup, and leave it alone.
    func testLookingDuringAMerge() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        try a.write("f", "two"); try a.backup()
        try b.write("f", "b again"); try b.backup()
        a.isAway = false
        var looked = 0
        let repo = try a.open()
        XCTAssertEqual(try Backup.run(repo, cancelled: {
            if repo.isMoved { looked += 1; _ = try? a.open().summary(); XCTAssertTrue(repo.isMoved) }
            return false
        }).warnings, [])
        XCTAssertGreaterThan(looked, 0)
        XCTAssertEqual(try texts(a), ["one", "two*"])
    }

    /// What the files of a computer were at each of its finished backups. Every one of those states has to stay
    /// just like that, however the drive came and went.
    private final class History {
        let m: Machine
        private var states: [(started: Date, files: [String: Data])] = []
        /// What every number of a version was shown for.
        private var numbers: [String: Data] = [:]
        private let cipher: Cipher

        init(_ m: Machine) throws {
            self.m = m
            let repo = try m.open()
            try repo.openShare()
            cipher = repo.cipher
        }

        /// Files are small enough to be one piece here.
        func remember() throws {
            var files: [String: Data] = [:]
            func visit(_ folder: String, _ relative: String) throws {
                for name in try Disk.list(folder) {
                    if try Disk.status(folder + "/" + name).kind == S_IFDIR { files[relative + name + "/"] = Data(); try visit(folder + "/" + name, relative + name + "/") } else {
                        let data = try Data(contentsOf: URL(fileURLWithPath: folder + "/" + name))
                        files[relative + name] = data.isEmpty ? Data() : cipher.hash(data)
                    }
                }
            }
            try visit(m.source, "")
            states.append((try XCTUnwrap(m.home.activities("Test").last?.run).started, files))
        }

        /// What isn't right in the catalog of a computer. Nothing may be lost, there twice, or in another order.
        func problems(on viewer: Machine? = nil) throws -> [String] {
            let c = try (viewer ?? m).open().catalog, me = try XCTUnwrap(c.computers().first { $0.name == m.name })
            let root = try XCTUnwrap(c.node(at: m.source, root: me.root))
            var result: [String] = [], paths: [Int64: String] = [root: ""]
            for (id, parent, name) in try c.db.query("SELECT id,parent,name FROM nodes ORDER BY id", [], { ($0.int(0), $0.int(1), $0.text(2)) }) {
                if let above = paths[parent] { paths[id] = above + (above.isEmpty ? "" : "/") + name }
            }
            func content(_ v: VersionRow) throws -> Data { try v.chunks.first.map { try c.object($0).hash } ?? Data() }
            let all = try c.versions(where: "created_run IN (SELECT id FROM runs WHERE computer=\(me.id)) ORDER BY id", []).filter { !(paths[$0.node] ?? "").isEmpty }
            let runs = try c.runs(where: "computer=?", [.int(me.id)])
            for (i, state) in states.enumerated() {
                let same = runs.filter { $0.started == state.started }
                guard same.count == 1, same[0].complete else { result.append("state \(i): \(same.map(\.complete))"); continue }
                var found: [String: Data] = [:]
                for v in all where v.createdRun <= same[0].id && (v.endedRun ?? .max) > same[0].id { found[paths[v.node]! + (v.kind == .folder ? "/" : "")] = try content(v) }
                for k in Set(found.keys).union(state.files.keys) where found[k] != state.files[k] {
                    result.append("state \(i) of \(states.count): \(k): \(state.files[k]?.hex.prefix(8) ?? "missing") became \(found[k]?.hex.prefix(8) ?? "missing")")
                }
            }
            for list in Dictionary(grouping: all, by: \.node).values {
                for (x, y) in zip(list, list.dropFirst()) {
                    if x.kind == y.kind, x.kind != .folder, x.endedRun == y.createdRun, x.chunks == y.chunks { result.append("twice: \(paths[x.node]!)") }
                    if (x.endedRun ?? .max) > y.createdRun { result.append("order: \(paths[x.node]!)") }
                }
                for v in list where v.kind == .file {
                    let key = "\(paths[v.node]!) \(v.id)", now = try content(v)
                    if let was = numbers[key], was != now { result.append("number: \(key)") }
                    numbers[key] = now
                }
            }
            return result
        }
    }

    /// A merge that is interrupted at any moment, by a lost drive, a stop or a crash, again and again. In between
    /// this computer goes on without the drive, and the other one with it.
    func testInterruptedAtRandom() throws {
        rounds(8) { round in
            let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
            try a.write("first", "first"); try a.create()
            let history = try History(a)
            try a.backup(); try history.remember()
            try b.write("first", "first"); try b.join(); try b.backup()
            var merges = 0, interrupted = 0
            func change(_ m: Machine) {
                for _ in 0..<Int.random(in: 1...4) {
                    let name = ["", "d/", "d/e/"].randomElement()! + "f\(Int.random(in: 0..<4))", path = m.source + "/" + name, aside = m.root + "/aside-" + m.name + "-" + name.replacingOccurrences(of: "/", with: "-")
                    switch Int.random(in: 0..<10) {
                    case 0..<4: try? m.write(name, random(Int.random(in: 0...200_000)))
                    case 4: try? m.write(name, "the same")
                    case 5: try? m.delete(name)
                    case 6: try? self.touch(m, name)
                    case 7: setxattr(path, "note", UUID().uuidString, 10, 0, 0)
                    // Goes away, and comes back some other time.
                    default: if rename(aside, path) != 0 { rename(path, aside) }
                    }
                }
            }
            func check(_ label: String) throws {
                XCTAssertEqual(try history.problems(), [], label)
                XCTAssertFalse(try a.open().isMoved, label)
            }
            for cycle in 0..<9 {
                a.isAway = true
                for _ in 0..<Int.random(in: 1...3) {
                    change(a)
                    XCTAssertTrue(try a.backup().offline)
                    try history.remember()
                }
                for attempt in 0..<Int.random(in: 1...4) {
                    let label = "round \(round) cycle \(cycle) attempt \(attempt)"
                    if attempt == 0 || Bool.random() {
                        change(b)
                        let r = try b.open()
                        r.lockExpires = 0
                        if Int.random(in: 0..<4) == 0 { _ = try r.cleanup(minimumWaste: 0) } else { _ = try Backup.run(r) }
                    }
                    a.isAway = false
                    let moment = Int.random(in: 1...18), how = Int.random(in: 0..<4), repo = try a.open()
                    var count = 0, isStopped = false, isKept = false
                    func pass() {
                        count += 1
                        guard count == moment else { return }
                        switch how {
                        case 0: a.isAway = true
                        case 1: isStopped = true
                        case 2:
                            for what in ["a", "share"] { XCTAssertNoThrow(try FileManager.default.copyItem(atPath: s.root + "/" + what, toPath: s.root + "/crashed-" + what)) }
                            isKept = true
                        default: repo.failBeforeLocalCommit = true
                        }
                    }
                    (repo.commitBytes, repo.lockExpires, repo.lookedAtLock) = (150_000, 0, pass)
                    var isMerging = false
                    let done = (try? Backup.run(repo, log: { _ in pass() }, cancelled: { pass(); isMerging = isMerging || repo.isMoved; return isStopped })) != nil
                    if isKept {
                        repo.catalog.db.close()
                        for what in ["a", "share"] {
                            try FileManager.default.removeItem(atPath: s.root + "/" + what)
                            try FileManager.default.moveItem(atPath: s.root + "/crashed-" + what, toPath: s.root + "/" + what)
                        }
                    }
                    if isMerging { merges += 1 }
                    if done && !isKept { try history.remember() } else if isMerging { interrupted += 1 }
                    try check(label)
                    if Bool.random() {
                        a.isAway = true
                        change(a)
                        XCTAssertTrue(try a.backup().offline, label)
                        try history.remember()
                        try check(label + ", away again")
                    }
                }
                a.isAway = false
                let repo = try a.open()
                repo.lockExpires = 0
                XCTAssertEqual(try Backup.run(repo).warnings, [])
                try history.remember()
                try check("round \(round) cycle \(cycle)")
                XCTAssertFalse(try Disk.exists(a.open().waitingFolder))
            }
            for m in [b, a] {
                XCTAssertEqual(try m.backup().warnings, [])
                XCTAssertEqual(try m.open().verify().problems, [], "round \(round)")
                try m.assertRestores("round \(round)")
            }
            XCTAssertEqual(try history.problems(on: b), [], "round \(round)")
            XCTAssertGreaterThan(interrupted, 1, "round \(round): of \(merges)")
        }
    }

    /// Another Mac took the place of this one, which still had something that nobody else has.
    func testReplaced() throws {
        let (s, a, _) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        try a.write("f", "two"); try a.backup()
        try a.write("f", "three"); try a.backup()
        let c = try Machine("c", s)
        try c.join(.continuing(1)); try c.backup()
        a.isAway = false
        for _ in 0..<2 {
            XCTAssertThrowsError(try a.backup()) {
                XCTAssertTrue("\($0)".hasPrefix("Another Mac took over") && "\($0)".contains("is only on this Mac: restore what you need of it before you remove the backup"), "\($0)")
            }
            XCTAssertGreaterThan(try a.open().summary().waiting, 0, "so that deleting it asks")
            XCTAssertEqual(try texts(a), ["one", "two", "three*"])
            XCTAssertEqual(try read(a, "f", .version(a.open().versions(of: a.source + "/f")[1].id)), "two")
        }
        XCTAssertEqual(try c.open().verify().problems, [])
    }

    /// What waits is deleted together with the backup, also when the backup changed.
    func testDeletingWhileSomethingWaits() throws {
        for merges in [false, true] {
            let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
            a.isAway = true
            try a.write("f", "two"); try a.backup()
            if merges { try b.write("f", "b again"); try b.backup() }
            a.isAway = false
            XCTAssertThrowsError(try a.open().deleteEverything()) { XCTAssertTrue("\($0)".contains("also has the files of b"), "\($0)") }
            XCTAssertEqual(try texts(a), ["one", "two*"], "nothing happened")
            XCTAssertEqual(try a.open().deleteEverything(alsoOfOthers: true), [])
            XCTAssertFalse(Disk.exists(s.destination))
        }
    }

    /// The drive goes away while the backup is being deleted. Then it can be tried again, also when something waits.
    func testDeletingAgain() throws {
        for isShared in [false, true] {
            let s = try Sandbox(), a = try Machine("a", s), b = try Machine("b", s)
            try a.create()
            for _ in 0..<3 { try a.write("f", random(1_800_000)); try a.backup() }
            if isShared { try b.join(); try b.backup() }
            a.isAway = true
            try a.write("f", "two"); try a.backup()
            a.isAway = false
            let repo = try a.open()
            repo.lookedAtLock = { if (try? s.dataFiles().contains("data-0001")) != true { a.isAway = true } }
            XCTAssertThrowsError(try repo.deleteEverything(alsoOfOthers: isShared))
            a.isAway = false
            XCTAssertFalse(try s.dataFiles().isEmpty)
            XCTAssertEqual(try a.open().deleteEverything(alsoOfOthers: isShared), [])
            XCTAssertFalse(Disk.exists(s.destination))
        }
    }

    /// Somebody looks for what is new on the share, while another process begins to keep things on this Mac.
    func testLookingWhileSomethingBeginsToWait() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        for i in 0..<3 { try b.write("f", "\(i)"); try b.backup() }
        _ = try b.open().cleanup(minimumWaste: 0)
        let repo = try a.open()
        try repo.openShare()
        a.isAway = true
        try a.write("f", "two"); try a.backup()
        a.isAway = false
        try repo.synchronize { _ in }
        XCTAssertEqual(try a.open().versions(of: a.source + "/f").count, 2)
        try a.backup()
        XCTAssertEqual(try texts(a), ["one", "two*"])
    }

    /// This Mac's disk is full. That is no damage on the share, and nothing is lost by it.
    func testFullDisk() throws {
        for isMerging in [false, true] {
            let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
            a.isAway = true
            for i in 0..<300 { try a.write("new\(i)", "\(i)") }
            try a.write("f", "two"); try a.backup()
            for i in 0..<300 { try b.write("a file with a long name, so that the catalog gets larger \(i)", "\(i) of b") }
            try b.backup()
            a.isAway = false
            let repo = try a.open()
            func fill() { _ = try? repo.catalog.db.number("PRAGMA max_page_count=1") }  // no more than it is now
            if !isMerging { fill() }
            XCTAssertThrowsError(try Backup.run(repo, cancelled: { if isMerging && repo.isMoved { fill() }; return false })) {
                XCTAssertEqual(($0 as? BackupError)?.code, ENOSPC, "\($0)")
            }
            a.isAway = true
            XCTAssertEqual(try read(a), "two")
            XCTAssertTrue(try a.backup().offline)
            a.isAway = false
            XCTAssertEqual(try a.backup().warnings, [])
            XCTAssertEqual(try texts(a), ["one", "two*"])
            try a.assertRestores()
        }
    }

    // MARK: Which version is which

    /// A number from before either still means the same version, or none.
    func testNumbers() throws {
        try numbers(afterAnOlderVersion: false)
        try numbers(afterAnOlderVersion: true)
    }

    private func numbers(afterAnOlderVersion isOlder: Bool) throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        for t in ["two", "three", "four", "five"] { try a.write("f", t); try a.backup() }
        var shown: [Int64: String] = [:]
        func remember() throws { for v in try a.open().versions(of: a.source + "/f") where v.isOnThisMac { shown[v.id] = try read(a, "f", .version(v.id)) } }
        func check() throws {
            for (id, text) in shown {
                do {
                    let now = try read(a, "f", .version(id))
                    XCTAssertEqual(now, text)
                } catch { XCTAssertTrue("\(error)".contains("has no version \(id)"), "\(error)") }
            }
        }
        try remember()
        XCTAssertEqual(shown.count, 4)
        try b.write("f", "b again"); try b.backup()
        a.isAway = false
        // Two of them get their new number on the share, and then it stops.
        let repo = try a.open()
        repo.commitBytes = 1
        var count = 0
        XCTAssertThrowsError(try Backup.run(repo, cancelled: {
            count += repo.isMoved ? 1 : 0
            if count > 2, isOlder { try? Catalog(path: repo.waitingFolder + "/catalog").db.run("DELETE FROM meta WHERE key='share_version'") }
            return count > 2
        }))
        a.isAway = true
        for t in ["six", "seven", "eight"] { try a.write("f", t); try a.backup() }
        try remember()
        a.isAway = false
        try a.backup()
        XCTAssertEqual(try texts(a), ["one", "two", "three", "four", "five", "six", "seven", "eight*"])
        try check()
        for v in try a.open().versions(of: a.source + "/f") { shown[v.id] = try read(a, "f", .version(v.id)) }
        for t in ["nine", "ten"] { try a.write("f", t); try a.backup() }
        try check()
    }

    /// A file goes away and comes back as it was. That isn't the version that ended.
    func testMovedAwayAndBack() throws {
        for isMissing in [false, true] {
            let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
            try a.write("other", "other"); try a.backup()
            a.isAway = true
            rename(a.source + "/f", a.root + "/elsewhere"); try a.backup()
            let without = try lastRun(a)
            rename(a.root + "/elsewhere", a.source + "/f"); try a.backup()
            let with = try lastRun(a)
            try b.write("f", "b again"); try b.backup()
            a.isAway = false
            if isMissing { rename(a.source, a.root + "/not connected") }  // so that this backup can't put it right
            try a.backup()
            XCTAssertEqual(try texts(a), ["one", "one*"])
            XCTAssertEqual(try names(a, without), ["other"])
            XCTAssertEqual(try names(a, with), ["f", "other"])
        }
    }

    /// Only the date of a file changed, and then it was deleted.
    func testTouchedAndDeleted() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        try a.write("other", "other"); try a.backup()
        a.isAway = true
        try touch(a, "f"); try a.backup()
        try a.delete("f"); try a.backup()
        let deleted = try lastRun(a)
        try b.write("f", "b again"); try b.backup()
        a.isAway = false
        try a.backup()
        XCTAssertEqual(try names(a, deleted), ["other"])
        XCTAssertEqual(try texts(a), ["one"])
    }

    /// A part was copied already when the other computer made its backup.
    func testCopiedInPart() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        try a.write("f", "two"); try a.write("big", random(3_000_000)); try a.backup()
        let size = try a.open().waitingBytes()
        try a.write("g", "g"); try a.backup()
        a.isAway = false
        var copied: Int64 = 0
        XCTAssertThrowsError(try Backup.run(a.open(), cancelled: { copied >= size }, progress: { copied = $0.copied }))
        a.isAway = true
        try touch(a, "f"); try a.backup()
        try b.write("f", "b again"); try b.backup()
        a.isAway = false
        rename(a.source, a.root + "/not connected")
        try a.backup()
        XCTAssertEqual(try texts(a), ["one", "two*"], "the same contents are one version")
        XCTAssertEqual(try a.open().versions(of: a.source + "/f")[0].modified, Date(timeIntervalSince1970: 1_600_000_000))
    }

    /// One backup in several commits, of which only some were copied.
    func testRunCopiedInPart() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        for i in 0..<6 { try a.write("big\(i)", random(1_500_000)) }
        let repo = try a.open()
        repo.commitSeconds = 0
        _ = try Backup.run(repo)
        let run = try lastRun(a), total = try a.open().waitingBytes()
        a.isAway = false
        var copied: Int64 = 0
        XCTAssertThrowsError(try Backup.run(a.open(), cancelled: { copied > total - 100_000 }, progress: { copied = $0.copied }))
        try b.write("f", "b again"); try b.backup()
        XCTAssertEqual(try b.open().catalog.runs().filter { $0.started == run }.map(\.complete), [false])
        try a.backup(); try b.backup()
        for m in [a, b] {
            let runs = try m.open().catalog.runs().filter { $0.started == run }
            XCTAssertEqual(runs.map(\.complete), [true])
            XCTAssertEqual(runs.map(\.newFiles), [6])
        }
        try a.assertRestores()
    }

    /// The share has a backup that this Mac doesn't know about, because it crashed right then. Without the drive, the same
    /// files are found again, and more happens to them.
    func testBackupMadeTwice() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        for name in ["same", "changed", "deleted", "back"] { try a.write(name, "1") }
        try a.backup()
        for name in ["same", "changed", "deleted", "back"] { try a.write(name, "2") }
        let repo = try a.open()
        repo.failBeforeLocalCommit = true
        XCTAssertThrowsError(try Backup.run(repo))
        a.isAway = true
        try a.write("changed", "3"); try a.delete("deleted"); try a.backup()
        let deleted = try lastRun(a)
        rename(a.source + "/back", a.root + "/aside"); try a.backup()
        rename(a.root + "/aside", a.source + "/back"); try a.write("changed", "4"); try a.backup()
        a.isAway = false
        try b.backup()
        try a.backup()
        XCTAssertEqual(try texts(a, "same"), ["1", "2*"])
        XCTAssertEqual(try texts(a, "changed"), ["1", "2", "3", "4*"])
        XCTAssertEqual(try texts(a, "deleted"), ["1", "2"])
        XCTAssertEqual(try texts(a, "back"), ["1", "2", "2*"])
        XCTAssertFalse(try names(a, deleted).contains("deleted"))
    }

    /// The same, but by the time that it is seen without the drive, it isn't what was there any more. Then it comes back.
    func testBackAfterABackupMadeTwice() throws {
        for isDeleted in [false, true] {
            let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
            try a.write("other", "other"); try a.write("f", "two")
            let repo = try a.open()
            repo.failBeforeLocalCommit = true
            XCTAssertThrowsError(try Backup.run(repo))
            a.isAway = true
            if isDeleted { try a.delete("f") } else { try a.write("f", "three") }
            try a.backup()
            let between = try lastRun(a)
            try a.write("f", "two"); try a.backup()
            let after = try lastRun(a)
            a.isAway = false
            try b.backup()
            rename(a.source, a.root + "/not connected")  // so that this backup can't put it right
            try a.backup()
            XCTAssertEqual(try texts(a), isDeleted ? ["one", "two", "two*"] : ["one", "two", "three", "two*"])
            XCTAssertEqual(try names(a, between), isDeleted ? ["other"] : ["f", "other"])
            XCTAssertEqual(try names(a, after), ["f", "other"])
        }
    }

    /// Some network drives can have two files whose names look the same.
    func testNamesThatLookTheSame() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        try a.write("x", "first"); try a.write("y", "the second one"); try a.backup()
        // This disk can't have both.
        for (name, new) in [("x", "cafe\u{301}"), ("y", "caf\u{E9}")] { try a.open().catalog.db.run("UPDATE nodes SET name=? WHERE name=?", [.text(new), .text(name)]) }
        try b.write("f", "b again"); try b.backup()
        a.isAway = false
        rename(a.source, a.root + "/not connected")
        try a.backup()
        let r = try a.open()
        try r.openShare()
        XCTAssertEqual(try r.catalog.versions(where: "node IN (SELECT id FROM nodes WHERE name LIKE 'caf%') AND ended_run IS NULL ORDER BY id", []).map {
            String(decoding: try r.reader.contents(of: r.catalog.object($0.chunks[0])), as: UTF8.self) + " \($0.size)"
        }, ["first 5", "the second one 14"])
    }

    /// What couldn't be added had a number too, which must not come back for something else.
    func testNumbersOfWhatIsLost() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        for _ in 0..<3 { try a.write("f", random(5000).hex); try a.backup() }
        let repo = try a.open(), all = try repo.catalog.versions(where: "node=? ORDER BY id", [.int(repo.find(a.source + "/f").node)])
        for v in all.dropFirst() {
            let at = try repo.catalog.object(v.chunks[0]).location
            try s.damage(repo.waitingFolder + "/" + DataFile.name(at.file), at: at.offset + 70)
        }
        try b.backup()
        a.isAway = false
        try a.write("f", "new")
        XCTAssertEqual(try a.backup().warnings, ["3 versions that were made without the drive couldn't be added to the backup, because part of the data is gone"])
        XCTAssertEqual(try texts(a), ["one", "new*"])
        XCTAssertGreaterThan(try a.open().versions(of: a.source + "/f")[0].id, all.last!.id)
    }

    /// The last commit reached the share, but this Mac doesn't know. What it makes without the drive gets other numbers.
    func testNumbersAfterACommitThatArrived() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        try a.write("f", "two")
        let repo = try a.open()
        repo.failBeforeLocalCommit = true
        XCTAssertThrowsError(try Backup.run(repo))
        a.isAway = true
        try a.write("f", "three"); try a.backup()
        let id = try a.open().versions(of: a.source + "/f")[0].id
        XCTAssertEqual(try read(a, "f", .version(id)), "three")
        a.isAway = false
        try b.backup(); try a.backup()
        XCTAssertEqual(try texts(a), ["one", "two", "three*"])
        do {
            let now = try read(a, "f", .version(id))
            XCTAssertEqual(now, "three")
        } catch { XCTAssertTrue("\(error)".contains("has no version"), "\(error)") }
    }

    // MARK: Damage

    /// The first record of a kind in what waits.
    private func place(_ repo: Repository, _ type: RecordType, after from: Location? = nil) throws -> Location {
        let start = try from ?? XCTUnwrap(repo.catalog.base()).end, reader = DataReader(directory: repo.waitingFolder, cipher: .none)
        var at = start
        while let h = RecordHeader(try reader.bytes(at: at, count: RecordHeader.size)), h.type != type { at.offset += 64 + h.storedLength }
        return at
    }

    /// Damage in what waits isn't copied, and only what is damaged is left out.
    func testDamageInWhatWaits() throws {
        for type in [RecordType.object, .list, .commit] {
            for merges in [false, true] {
                let label = "\(type) \(merges)", (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
                a.isAway = true
                try a.write("f", random(5000).hex); try a.backup()  // the first record
                try a.write("g", "g"); try a.write("f", "three"); try a.backup()
                let repo = try a.open(), at = try place(repo, type)
                try s.damage(repo.waitingFolder + "/" + DataFile.name(at.file), at: at.offset + 70)
                if merges { try b.write("f", "b again"); try b.backup() }
                a.isAway = false
                XCTAssertEqual(try a.backup().warnings, type == .object ? ["1 version that was made without the drive couldn't be added to the backup, because part of the data is gone"] : [], label)
                XCTAssertFalse(try Disk.exists(a.open().waitingFolder), label)
                XCTAssertEqual(try texts(a).map { $0.count > 100 ? "long" : $0 }, type == .object ? ["one", "three*"] : ["one", "long", "three*"], label)
                XCTAssertEqual(try b.backup().warnings, [], label)
                for m in [a, b] { XCTAssertEqual(try m.open().verify().problems, [], label); try m.assertRestores(label) }
            }
        }
    }

    /// Attributes are shared by many files, so their damage may not take the contents along.
    func testDamagedAttributes() throws {
        let (s, a, _) = try pair(); defer { withExtendedLifetime(s) {} }
        a.isAway = true
        for name in ["x", "y"] { try a.write(name, "old " + name); setxattr(a.source + "/" + name, "note", "hello", 5, 0, 0) }
        try a.backup()
        let repo = try a.open(), v = try XCTUnwrap(repo.catalog.versions(where: "node=?", [.int(repo.find(a.source + "/x").node)]).first)
        let at = try repo.catalog.object(XCTUnwrap(v.metadata)).location
        try a.write("y", "new y"); try a.backup()
        try s.damage(repo.waitingFolder + "/" + DataFile.name(at.file), at: at.offset + 70)
        a.isAway = false
        let warnings = try a.backup().warnings
        XCTAssertEqual(warnings, ["3 versions that were made without the drive were added without their attributes, because those are damaged"])
        XCTAssertEqual(try texts(a, "x"), ["old x*"])
        XCTAssertEqual(try texts(a, "y"), ["old y", "new y*"])
        try a.assertRestores()  // those of the current ones were read again
    }

    /// The other computer still has what is damaged on the drive, and the message says so.
    func testAdviceForDamagedLists() throws {
        let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
        try a.write("f", "two"); try a.backup()
        let commit = try a.open().catalog.head().commit
        try a.write("f", "three"); try a.backup()
        try s.damage(s.destination + "/" + DataFile.name(commit.file), at: commit.offset + 70)
        XCTAssertThrowsError(try b.backup()) {
            let text = "\($0)"
            XCTAssertNotNil(text.range(of: "on the other computers.*turnback verify --repair.*turnback rebuild", options: .regularExpression), text)
        }
        XCTAssertEqual(try a.open().verify(repairing: true).problems, [])
        try b.backup()
        XCTAssertEqual(try texts(a), ["one", "two", "three*"])
        XCTAssertFalse(ListsUnreadable(reason: "", backup: "Test").description.contains("other computers"))
    }

    /// The new part of the share is in the same places as what waits here.
    func testRebuildWithoutTheCatalogCopy() throws {
        for isDamaged in [false, true] {
            let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
            a.isAway = true
            try a.write("f", "two"); try a.backup()
            if isDamaged { let r = try a.open(); try s.damage(r.waitingFolder + "/" + DataFile.name(r.catalog.head().commit.file), at: r.catalog.head().commit.offset + 70) }
            try b.write("f", "b again"); try b.write("g", random(100_000)); try b.backup()
            unlink(s.destination + "/catalog")
            a.isAway = false
            try a.open().rebuild()
            XCTAssertEqual(try texts(a), ["one", "two*"])
            XCTAssertEqual(try a.backup().warnings, [])
            XCTAssertEqual(try a.open().verify().problems, [])
        }
    }

    /// Whatever adds it to the backup also tells what is missing.
    func testTellsWhatIsLost() throws {
        for what in ["rebuild", "cleanup", "repair"] {
            let (s, a, b) = try pair(); defer { withExtendedLifetime(s) {} }
            let steady = try a.open().catalog.head().end
            try a.write("steady", random(5000)); try a.backup()
            a.isAway = true
            try a.write("f", random(50_000).hex); try a.backup()
            let repo = try a.open(), at = try place(repo, .object)
            try a.write("f", "three"); try a.backup()
            try s.damage(repo.waitingFolder + "/" + DataFile.name(at.file), at: at.offset + 500)
            if what == "repair" { try s.damage(s.destination + "/" + DataFile.name(steady.file), at: steady.offset + 70) }
            try b.write("f", "b again"); try b.backup()
            a.isAway = false
            let expected = "1 version that was made without the drive couldn't be added to the backup, because part of the data is gone"
            switch what {
            case "rebuild":
                let r = try a.open()
                try r.rebuild()
                XCTAssertEqual(r.warnings, [expected])
            case "cleanup":
                XCTAssertEqual(try a.open().cleanup().problems, [expected])
                XCTAssertEqual(a.home.cleanups("Test").last?.warnings, [expected])
            default:
                var said: [String] = []
                _ = try a.open().verify(repairing: true, log: { said.append($0) })
                XCTAssertTrue(said.contains(expected), "\(said)")
            }
            XCTAssertEqual(try texts(a), ["one", "three*"], what)
            XCTAssertEqual(try a.backup().warnings, [], what)
        }
    }
}
