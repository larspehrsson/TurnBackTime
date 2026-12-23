import Foundation

// The layout on the share. FORMAT.md describes it in full; keep the two in step.

public struct RepositoryInfo: Codable {
    static let fileName = "repository.json"
    static let currentFormat = 2

    /// 1 for one computer, 2 when several share the backup. Older programs, which would take the
    /// files of the others for deleted ones, refuse 2.
    var format: Int
    var id: UUID
    var created: Date
    /// "none" or "aes-256-gcm".
    var encryption: String
    var lockedKey: LockedKey?
}

struct Location: Codable, Equatable {
    var file: Int
    var offset: Int64
}

enum RecordType: UInt8 {
    case object = 1  // file contents or metadata
    case list = 2    // what a commit added, as JSON lines
    case commit = 3  // makes everything before it count
}

enum Codec: UInt8 {
    case raw = 0
    case zstd = 1
}

struct RecordHeader {
    static let size = 64
    static let magic = Data("TBR1".utf8)

    var type: RecordType
    var codec: Codec
    var storedLength: Int64
    var rawLength: Int64
    var hash: Data

    func encoded() -> Data {
        var d = Self.magic
        d.append(type.rawValue)
        d.append(codec.rawValue)
        d.appendLE(UInt16(0))
        d.appendLE(storedLength)
        d.appendLE(rawLength)
        d.append(hash)
        d.appendLE(UInt32(0))
        d.appendLE(CRC32.checksum(d))
        return d
    }

    init(type: RecordType, codec: Codec, storedLength: Int64, rawLength: Int64, hash: Data) {
        self.type = type
        self.codec = codec
        self.storedLength = storedLength
        self.rawLength = rawLength
        self.hash = hash
    }

    init?(_ data: Data) {
        let d = Data(data)
        guard d.count == Self.size, d.prefix(4) == Self.magic,
            d.readLE(UInt32.self, at: 60) == CRC32.checksum(d.prefix(60)),
            let type = RecordType(rawValue: d[4]), let codec = Codec(rawValue: d[5])
        else { return nil }
        self.type = type
        self.codec = codec
        storedLength = d.readLE(Int64.self, at: 8)
        rawLength = d.readLE(Int64.self, at: 16)
        hash = Data(d[24..<56])
        guard storedLength >= 0, rawLength >= 0 else { return nil }
    }
}

enum DataFile {
    static let headerSize: Int64 = 32
    static let magic = Data("TBDATA01".utf8)

    static func name(_ number: Int) -> String { String(format: "data-%04d", number) }

    static func number(_ name: String) -> Int? {
        guard name.hasPrefix("data-"), let n = Int(name.dropFirst(5)), n > 0, self.name(n) == name
        else { return nil }
        return n
    }

    static func header(repository: UUID, number: Int) -> Data {
        var d = magic
        d.append(repository.bytes)
        d.appendLE(UInt32(number))
        d.appendLE(CRC32.checksum(d))
        return d
    }
}

/// The last 64 bytes of every commit. Finding one is how a commit is recognised as complete.
struct Trailer {
    static let size = 64
    static let magic = Data("TBTRAIL1".utf8)

    var repository: UUID
    var sequence: Int64
    var commitOffset: Int64
    var ownOffset: Int64

    func encoded() -> Data {
        var d = Self.magic
        d.append(repository.bytes)
        d.appendLE(sequence)
        d.appendLE(commitOffset)
        d.appendLE(ownOffset)
        d.append(Data(count: 12))
        d.appendLE(CRC32.checksum(d))
        return d
    }

    init(repository: UUID, sequence: Int64, commitOffset: Int64, ownOffset: Int64) {
        self.repository = repository
        self.sequence = sequence
        self.commitOffset = commitOffset
        self.ownOffset = ownOffset
    }

    /// Accepts only a trailer of this repository that sits where it says it does, so a copy
    /// of a backup inside a backup can't be mistaken for the real thing.
    init?(_ data: Data, repository: UUID, at offset: Int64) {
        let d = Data(data)
        guard d.count == Self.size, d.prefix(8) == Self.magic, d[8..<24] == repository.bytes,
            d.readLE(UInt32.self, at: 60) == CRC32.checksum(d.prefix(60)),
            d.readLE(Int64.self, at: 40) == offset,
            (0..<1 << 62).contains(d.readLE(Int64.self, at: 24))  // there has to be a next one
        else { return nil }
        self.repository = repository
        sequence = d.readLE(Int64.self, at: 24)
        commitOffset = d.readLE(Int64.self, at: 32)
        ownOffset = offset
    }
}

struct Commit: Codable {
    var sequence: Int64
    var time: Date
    /// True when the lists hold the whole catalog, not just what changed.
    var full: Bool
    var previous: Location?
    var lists: [Location]
    var run: RunInfo?
    /// What is supposed to be in these places, so that an older list or commit of the same backup
    /// can't be put there. Nil from versions that didn't write it.
    var previousHash: String?
    var listHashes: [String]?
}

public struct RunInfo: Codable {
    public var id: Int64
    public var started: Date
    /// Time of the latest commit in this run.
    public var finished: Date
    /// False when the run was interrupted after saving part of its work.
    public var complete: Bool
    public var newFiles: Int64 = 0
    public var changedFiles: Int64 = 0
    public var removedFiles: Int64 = 0
    public var bytesRead: Int64 = 0
    public var bytesStored: Int64 = 0
    /// What the backup holds after this run.
    public var totalFiles: Int64 = 0
    public var totalBytes: Int64 = 0
    /// Which computer made it. Nil from before there could be several.
    public var computer: Int64?
}

/// One line in a list.
struct Entry: Codable {
    struct Node: Codable { var id: Int64; var parent: Int64; var name: String }
    struct Object: Codable {
        var id: Int64
        var hash: String
        var file: Int
        var offset: Int64
        var stored: Int64
        var raw: Int64
    }
    struct End: Codable { var version: Int64; var run: Int64 }

    var node: Node?
    var object: Object?
    var version: VersionRow?
    var end: End?
    var run: RunInfo?
    var computer: Computer?
}

enum FileKind: Int, Codable {
    case file = 1
    case folder = 2
    case symlink = 3
}

struct VersionRow: Codable, Equatable {
    var id: Int64 = 0
    var node: Int64
    var createdRun: Int64
    var endedRun: Int64?
    var kind: FileKind
    var size: Int64
    var modified: Int64
    var changed: Int64
    var born: Int64
    var mode: Int64
    var uid: Int64
    var gid: Int64
    var flags: Int64
    var link: String?
    var metadata: Int64?
    var chunks: [Int64] = []
}

extension UUID {
    var bytes: Data { withUnsafeBytes(of: uuid) { Data($0) } }
}

enum JSON {
    static func encoder(pretty: Bool = false) -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }
}
