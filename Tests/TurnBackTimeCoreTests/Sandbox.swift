import XCTest
@testable import TurnBackTimeCore

/// A made-up Mac, share and source folder in a temporary folder.
final class Sandbox {
    let root: String
    var home: Home { Home(path: root + "/home") }
    var source: String { root + "/source" }
    var share: String { root + "/share" }
    var destination: String { share + "/Test.turnbacktime" }
    var config: BackupConfig
    /// Encrypted unless a test says otherwise, so every test also tests encryption.
    var password: String? = "correct hørse"

    /// A folder on a real network drive, when TURNBACK_TEST_SHARE says where to make one.
    private let realShare = ProcessInfo.processInfo.environment["TURNBACK_TEST_SHARE"].map { $0 + "/test-" + UUID().uuidString }

    var isOnRealShare: Bool { realShare != nil }

    init() throws {
        LockedKey.allowWeakForTests = true
        Repository.diskForTests = (500_000_000_000, 1_000_000_000_000)
        root = Disk.resolve(NSTemporaryDirectory())! + "/turnbacktime-test-\(UUID().uuidString)"
        for d in ["", "/source"] { try FileManager.default.createDirectory(atPath: root + d, withIntermediateDirectories: true) }
        try FileManager.default.createDirectory(atPath: realShare ?? root + "/share", withIntermediateDirectories: true)
        if let realShare { symlink(realShare, root + "/share") }
        config = BackupConfig(name: "Test", destination: root + "/share/Test.turnbacktime", sources: [root + "/source"])
    }

    deinit {
        if let realShare {
            // Not through the recycle bin of the drive, where everything would stay.
            for case let name as String in FileManager.default.enumerator(atPath: realShare) ?? .init() {
                let path = realShare + "/" + name
                if (try? Disk.status(path).kind) == S_IFREG { try? Disk.discard(path) }
            }
            try? FileManager.default.removeItem(atPath: realShare)
        }
        _ = try? Self.shell("/bin/chmod", "-R", "-N", root)
        _ = try? Self.shell("/usr/bin/chflags", "-R", "nouchg", root)
        _ = try? Self.shell("/bin/chmod", "-R", "u+rwX", root)
        try? FileManager.default.removeItem(atPath: root)
    }

    @discardableResult
    static func shell(_ tool: String, _ arguments: String..., input: String? = nil, in folder: String? = nil) throws -> String {
        let p = Process(), out = Pipe(), inp = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = inp
        if let folder { p.currentDirectoryURL = URL(fileURLWithPath: folder) }
        try p.run()
        DispatchQueue.global().async { if let input { inp.fileHandleForWriting.write(Data(input.utf8)) }; try? inp.fileHandleForWriting.close() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    func write(_ path: String, _ content: Data) throws {
        let full = source + "/" + path
        try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try content.write(to: URL(fileURLWithPath: full))
    }

    func write(_ path: String, _ text: String) throws { try write(path, Data(text.utf8)) }
    func delete(_ path: String) throws { try FileManager.default.removeItem(atPath: source + "/" + path) }

    func create() throws -> Repository { try Repository.create(config, password: password, home: home, iterations: 1000) }
    func connect() throws -> Repository { try Repository.connect(to: destination, password: password, home: home) }

    /// Opens the backup afresh, as a new process would.
    func open() throws -> Repository {
        let r = try Repository(config, home: home)
        r.maxFileSize = maxFileSize
        return r
    }
    var maxFileSize: Int64 = 1 << 30

    @discardableResult
    func backup() throws -> BackupReport { try Backup.run(open()) }

    @discardableResult
    func restore(_ path: String = "", _ selection: Restore.Selection = .latest, overwrite: Bool = false) throws -> (String, RestoreReport) {
        let to = root + "/restored-\(UUID().uuidString)"
        let original = path.isEmpty ? source : source + "/" + path
        let r = try Restore.run(open(), path: original, selection: selection, to: to, overwrite: overwrite)
        return (to + "/" + (original as NSString).lastPathComponent, r)
    }

    /// Everything that can be compared about a tree.
    static func snapshot(_ root: String, dates: Bool = true) throws -> [String: String] {
        var result: [String: String] = [:]
        func visit(_ path: String, _ relative: String) throws {
            let s = try Disk.status(path)
            var text = "mode \(String(s.st_mode, radix: 8)) flags \(FileTimes.restorableFlags(Int64(s.st_flags)))"
            if dates { text += " modified \(s.modified) born \(s.born)" }
            if let m = try ExtendedMetadata.read(path) {
                text += " attributes \(m.attributes.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.hex)" }) acl \(m.acl ?? "-")"
            }
            switch s.kind {
            case S_IFLNK: text += " link " + (try FileManager.default.destinationOfSymbolicLink(atPath: path))
            case S_IFDIR: for n in try Disk.list(path) { try visit(path + "/" + n, relative + "/" + n) }
            default: text += " size \(s.st_size) hash \(sha256(try Data(contentsOf: URL(fileURLWithPath: path))).hex)"
            }
            result[relative] = text
        }
        try visit(root, "")
        return result
    }

    func assertRestores(_ message: String = "", dates: Bool = true, file: StaticString = #filePath, line: UInt = #line) throws {
        let (path, report) = try restore()
        XCTAssertEqual(report.failures, [], message, file: file, line: line)
        XCTAssertEqual(report.notes, [], message, file: file, line: line)
        let a = try Self.snapshot(source, dates: dates), b = try Self.snapshot(path, dates: dates)
        for key in Set(a.keys).union(b.keys) where a[key] != b[key] {
            XCTFail("\(message) \(key): \(a[key] ?? "missing") -> \(b[key] ?? "missing")", file: file, line: line)
        }
        _ = try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
    }

    /// The network drive goes away, and comes back.
    func unplug() { rename(share, root + "/unplugged") }
    func plugIn() { rename(root + "/unplugged", share) }

    func dataFiles() throws -> [String] { try Disk.list(destination).filter { DataFile.number($0) != nil } }

    /// Changes one byte in the middle of something stored.
    func damage(_ file: String, at offset: Int64) throws {
        let f = try File(file, O_RDWR)
        var byte = try f.read(at: offset, count: 1)
        byte[0] ^= 0xFF
        _ = byte.withUnsafeBytes { pwrite(f.fd, $0.baseAddress, 1, offset) }
    }
}

/// Runs rounds that don't depend on each other, a few at a time: they mostly wait for the disk.
func rounds(_ count: Int, _ body: @escaping (Int) throws -> Void) {
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 3
    for i in 0..<count { queue.addOperation { do { try body(i) } catch { XCTFail("round \(i): \(error)") } } }
    queue.waitUntilAllOperationsAreFinished()
}

func random(_ count: Int) -> Data {
    var d = Data(count: count)
    d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, count) }
    return d
}
