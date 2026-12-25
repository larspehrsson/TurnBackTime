import CryptoKit
import Foundation
import libzstd

public struct BackupError: Error, CustomStringConvertible, LocalizedError {
    public let message: String
    /// The errno behind the failure, when there is one.
    public let code: Int32?

    public init(_ message: String, code: Int32? = nil) {
        self.message = message
        self.code = code
    }

    static func posix(_ action: String, _ path: String, _ code: Int32 = errno) -> BackupError {
        BackupError("\(action) \(path): \(String(cString: strerror(code)))", code: code)
    }

    public var description: String { message }
    public var errorDescription: String? { message }
}

func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }

    init?(hex: String) {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0 else { return nil }
        func value(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            default: return nil
            }
        }
        self.init(capacity: digits.count / 2)
        for i in stride(from: 0, to: digits.count, by: 2) {
            guard let high = value(digits[i]), let low = value(digits[i + 1]) else { return nil }
            append(high << 4 | low)
        }
    }

    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    /// Reads a little-endian integer at a position counted from the start of this data.
    func readLE<T: FixedWidthInteger>(_ type: T.Type, at position: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: position, as: T.self)) }
    }

    var isAllZero: Bool {
        withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return true }
            // Equal to itself shifted by one byte, and starting with zero, means all zero.
            return raw[0] == 0 && memcmp(base, base + 1, raw.count - 1) == 0
        }
    }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i in
        (0..<8).reduce(UInt32(i)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }

    static func checksum(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { table[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) }
    }
}

enum Zstd {
    static func compress(_ data: Data, level: Int32 = 3) throws -> Data {
        var out = Data(count: ZSTD_compressBound(data.count))
        let written = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                ZSTD_compress(dst.baseAddress, dst.count, src.baseAddress, src.count, level)
            }
        }
        guard ZSTD_isError(written) == 0 else { throw BackupError("Compression failed") }
        out.count = written
        return out
    }

    static func decompress(_ data: Data, size: Int) throws -> Data {
        if size == 0 { return Data() }
        var out = Data(count: size)
        let written = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                ZSTD_decompress(dst.baseAddress, dst.count, src.baseAddress, src.count)
            }
        }
        guard ZSTD_isError(written) == 0, written == size else { throw BackupError("Decompression failed") }
        return out
    }

    static func compressFile(from source: String, to target: String) throws {
        guard let ctx = ZSTD_createCCtx() else { throw BackupError("Out of memory") }
        defer { ZSTD_freeCCtx(ctx) }
        ZSTD_CCtx_setParameter(ctx, ZSTD_c_compressionLevel, 3)
        ZSTD_CCtx_setParameter(ctx, ZSTD_c_checksumFlag, 1)
        let input = try File(source, O_RDONLY)
        let output = try File(target, O_WRONLY | O_CREAT | O_TRUNC)
        var outBuffer = Data(count: 4 << 20)
        while true {
            let block = try input.readUpTo(4 << 20)
            let mode = block.isEmpty ? ZSTD_e_end : ZSTD_e_continue
            try block.withUnsafeBytes { src in
                var inBuf = ZSTD_inBuffer(src: src.baseAddress, size: src.count, pos: 0)
                var remaining = 0
                repeat {
                    let produced = try outBuffer.withUnsafeMutableBytes { dst -> Int in
                        var outBuf = ZSTD_outBuffer(dst: dst.baseAddress, size: dst.count, pos: 0)
                        remaining = ZSTD_compressStream2(ctx, &outBuf, &inBuf, mode)
                        guard ZSTD_isError(remaining) == 0 else { throw BackupError("Compression failed") }
                        return outBuf.pos
                    }
                    try output.write(outBuffer.prefix(produced))
                } while inBuf.pos < inBuf.size || (block.isEmpty && remaining > 0)
            }
            if block.isEmpty { break }
        }
        try output.sync()
    }

    /// `limit` is for a file that somebody made to fill the disk. A catalog gets at most a few times smaller.
    static func decompressFile(from source: String, to target: String, limit: Int64? = nil) throws {
        guard let ctx = ZSTD_createDCtx() else { throw BackupError("Out of memory") }
        defer { ZSTD_freeDCtx(ctx) }
        let input = try File(source, O_RDONLY)
        let output = try File(target, O_WRONLY | O_CREAT | O_TRUNC)
        var outBuffer = Data(count: 4 << 20)
        var last = 1
        var room = try limit ?? (64 << 20) + 50 * Disk.status(source).st_size
        while case let block = try input.readUpTo(4 << 20), !block.isEmpty {
            try block.withUnsafeBytes { src in
                var inBuf = ZSTD_inBuffer(src: src.baseAddress, size: src.count, pos: 0)
                var full = false
                // Asking for more after the end would look like the start of another one.
                while inBuf.pos < inBuf.size || (full && last != 0) {
                    let produced = try outBuffer.withUnsafeMutableBytes { dst -> Int in
                        var outBuf = ZSTD_outBuffer(dst: dst.baseAddress, size: dst.count, pos: 0)
                        last = ZSTD_decompressStream(ctx, &outBuf, &inBuf)
                        guard ZSTD_isError(last) == 0 else { throw BackupError("\(source) is damaged") }
                        full = outBuf.pos == outBuf.size
                        return outBuf.pos
                    }
                    room -= Int64(produced)
                    guard room >= 0 else { throw BackupError("\(source) is damaged") }
                    try output.write(outBuffer.prefix(produced))
                }
            }
        }
        guard last == 0 else { throw BackupError("\(source) is incomplete") }
    }
}

/// A file descriptor that closes itself and reports errors with the path.
///
/// It also gets around a problem with network drives. A server gives a new file the number of a
/// deleted one. If that was a folder, deleted by another computer, this Mac still remembers the
/// number as a folder and answers "Is a directory" to the first read or write. Opening the file
/// again is enough to correct that.
final class File {
    let fd: Int32
    let path: String
    private let access: Int32
    private var reopened = 0

    init(_ path: String, _ flags: Int32, mode: mode_t = 0o600) throws {
        fd = open(path, flags | O_CLOEXEC, mode)
        self.path = path
        access = flags & (O_ACCMODE | O_APPEND | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 { throw BackupError.posix("Can't open", path) }
    }

    deinit { close(fd) }

    /// Call after an error. True if it was the mix-up described above, and is worth another try.
    private func recovered() -> Bool {
        guard errno == EISDIR, reopened < 5 else { return false }
        reopened += 1
        let position = lseek(fd, 0, SEEK_CUR)
        let new = open(path, access | O_CLOEXEC)
        guard new >= 0 else { return false }
        defer { close(new) }
        var s = stat()
        // A real folder can't be read like a file, however often it is opened.
        guard fstat(new, &s) == 0, s.kind == S_IFREG, position >= 0, s.st_size >= position else { return false }
        guard lseek(new, position, SEEK_SET) == position, dup2(new, fd) == fd else { return false }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return true
    }

    func size() throws -> Int64 {
        var s = stat()
        guard fstat(fd, &s) == 0 else { throw BackupError.posix("Can't read", path) }
        return s.st_size
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0 {
                    if errno == EINTR || recovered() { continue }
                    throw BackupError.posix("Can't write", path)
                }
                done += n
            }
        }
    }

    func readUpTo(_ count: Int) throws -> Data {
        var out = Data(count: count)
        let n = try out.withUnsafeMutableBytes { raw -> Int in
            while true {
                let n = Darwin.read(fd, raw.baseAddress, count)
                if n >= 0 { return n }
                if errno != EINTR && !recovered() { throw BackupError.posix("Can't read", path) }
            }
        }
        out.count = n
        return out
    }

    /// Reads at a position. Returns less than asked for only at the end of the file.
    func read(at offset: Int64, count: Int) throws -> Data {
        var out = Data(count: count)
        let total = try out.withUnsafeMutableBytes { raw -> Int in
            var done = 0
            while done < count {
                let n = pread(fd, raw.baseAddress! + done, count - done, offset + Int64(done))
                if n == 0 { break }
                if n < 0 {
                    if errno == EINTR || recovered() { continue }
                    throw BackupError.posix("Can't read", path)
                }
                done += n
            }
            return done
        }
        out.count = total
        return out
    }

    /// Waits until the data is on the disk, not just in a cache.
    func sync() throws {
        // Network shares may not support F_FULLFSYNC; fsync asks the server to flush instead.
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        guard fsync(fd) == 0 else { throw BackupError.posix("Can't flush", path) }
    }
}

enum Disk {
    /// Makes new, renamed and deleted names in a folder durable. Not all servers support it.
    static func syncDirectory(_ path: String) {
        if let dir = try? File(path, O_RDONLY) { try? dir.sync() }
    }

    /// For tests: what a network drive still tells about files that aren't open, after another computer changed them.
    static var rememberedForTests: [String: stat] = [:]

    static func status(_ path: String) throws -> stat {
        if let old = rememberedForTests[path] { return old }
        var s = stat()
        guard lstat(path, &s) == 0 else { throw BackupError.posix("Can't read", path) }
        return s
    }

    static func exists(_ path: String) -> Bool {
        var s = stat()
        return lstat(path, &s) == 0
    }

    /// A small file. Unlike FileManager, tells why it can't be read.
    static func read(_ path: String) throws -> Data {
        let file = try File(path, O_RDONLY)
        return try file.read(at: 0, count: Int(file.size()))
    }

    /// Names in a folder, sorted. Throws rather than return a partial list.
    static func list(_ path: String) throws -> [String] {
        guard let dir = opendir(path) else { throw BackupError.posix("Can't open folder", path) }
        defer { closedir(dir) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { throw BackupError.posix("Can't list folder", path) }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names.sorted()
    }

    /// For tests: the number of a file that another computer has open. A network drive then
    /// renames and empties it, but doesn't delete or replace it.
    static var openElsewhereForTests: ino_t?

    private static func isOpenElsewhere(_ path: String) -> Bool {
        openElsewhereForTests != nil && (try? status(path))?.st_ino == openElsewhereForTests
    }

    /// Renames, replacing what is there. A network drive can briefly say that a file that was
    /// just written doesn't exist; that passes.
    static func move(_ from: String, to: String) throws {
        if isOpenElsewhere(to) { throw BackupError.posix("Can't replace", to, EBUSY) }
        for attempt in 0... {
            if rename(from, to) == 0 { return }
            let code = errno
            guard code == ENOENT, attempt < 5, exists(from) else { throw BackupError.posix("Can't replace", to, code) }
            usleep(100_000 << UInt32(attempt))
        }
    }

    /// Deletes a file on the share so that its space is really freed. Many network drives move
    /// deleted files to a recycle bin, so it is emptied first, and gets a name that recycle
    /// bins are commonly set to ignore.
    static func discard(_ path: String) throws {
        let temp = path + ".tmp"
        try move(path, to: temp)
        truncate(temp, 0)
        try remove(temp)
    }

    static func remove(_ path: String) throws {
        if isOpenElsewhere(path) { throw BackupError.posix("Can't delete", path, EBUSY) }
        guard unlink(path) == 0 else { throw BackupError.posix("Can't delete", path) }
    }

    /// Where the disk is connected that this is on.
    static func mountPoint(of path: String) -> String? {
        var s = statfs()
        guard statfs(path, &s) == 0 else { return nil }
        return withUnsafePointer(to: &s.f_mntonname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
    }

    static func resolve(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    /// What a symbolic link says, or nil if it can't be read.
    static func linkText(_ path: String) -> String? {
        var text = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        return readlink(path, &text, Int(PATH_MAX)) >= 0 ? String(cString: text) : nil
    }

    /// The real place of `path`, also when it (partly) doesn't exist. If it is a link itself,
    /// that link isn't followed.
    static func settle(_ path: String) -> String {
        var s = stat()
        if lstat(path, &s) == 0, s.kind != S_IFLNK, let real = resolve(path) { return real }
        var parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let name = parts.popLast() else { return "/" }
        let parentPath = "/" + parts.joined(separator: "/")
        let parent = resolve(parentPath) ?? settle(parentPath)
        switch name {
        case ".": return parent
        case "..": return (parent as NSString).deletingLastPathComponent
        default: return join(parent, name)
        }
    }

    static func join(_ dir: String, _ name: String) -> String {
        dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }

    static func writeAtomically(_ data: Data, to path: String) throws {
        let temp = path + ".tmp"
        do {
            let file = try File(temp, O_WRONLY | O_CREAT | O_TRUNC)
            try file.write(data)
            try file.sync()
        }
        try move(temp, to: path)
        syncDirectory((path as NSString).deletingLastPathComponent)
    }
}

extension stat {
    var kind: mode_t { st_mode & S_IFMT }
    var modified: Int64 { Int64(st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st_mtimespec.tv_nsec) }
    var changed: Int64 { Int64(st_ctimespec.tv_sec) * 1_000_000_000 + Int64(st_ctimespec.tv_nsec) }
    var born: Int64 { Int64(st_birthtimespec.tv_sec) * 1_000_000_000 + Int64(st_birthtimespec.tv_nsec) }
    /// An iCloud-style placeholder: the name is here but the contents are not.
    var isCloudOnly: Bool { st_flags & 0x4000_0000 != 0 }
}
