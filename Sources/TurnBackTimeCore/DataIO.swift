import Foundation

/// Appends records to the data files as one continuous stream.
final class DataWriter {
    private let directory: String
    private let repository: UUID
    private let maxFileSize: Int64
    private var output: File?
    private var buffer = Data()
    private(set) var position: Location
    private(set) var bytesWritten: Int64 = 0
    /// The data files that this made, as long as no commit can be in them.
    private(set) var started: [Int] = []

    /// For tests: pretend the share disappears after this many bytes.
    var failAfterBytes: Int64?
    /// Throws when this may no longer write, see `Repository.confirmLock`.
    var mayWrite: () throws -> Void = {}

    /// Continues at the end of the last commit. Anything after that point is unfinished work
    /// from an interrupted backup, and is cut off; the caller has checked that it is.
    /// With `startingAfter`, nothing is cut off, and it begins with a file after that one.
    init(directory: String, repository: UUID, maxFileSize: Int64, resumeAt end: Location, startingAfter last: Int? = nil) throws {
        self.directory = directory
        self.repository = repository
        self.maxFileSize = maxFileSize
        position = end
        if let last {
            position = Location(file: last, offset: 0)
            return
        }
        guard end.file > 0 else { return }
        let file = try File(Disk.join(directory, DataFile.name(end.file)), O_RDWR)
        guard try file.size() >= end.offset else { throw BackupError("\(file.path) is shorter than expected") }
        guard ftruncate(file.fd, end.offset) == 0, lseek(file.fd, end.offset, SEEK_SET) == end.offset
        else { throw BackupError.posix("Can't continue", file.path) }
        output = file
    }

    func append(_ header: RecordHeader, _ payload: Data) throws -> Location {
        let size = Int64(RecordHeader.size + payload.count)
        if output == nil || (position.offset + size > maxFileSize && position.offset > DataFile.headerSize) {
            try startNewFile()
        }
        let location = position
        try put(header.encoded())
        try put(payload)
        return location
    }

    /// Goes straight after the commit record, in the same file.
    func appendTrailer(sequence: Int64, commit: Location) throws {
        started.removeAll()
        try put(Trailer(repository: repository, sequence: sequence, commitOffset: commit.offset,
                        ownOffset: position.offset).encoded())
        try flush()
        try output?.sync()
    }

    func startNewFile() throws {
        try flush()
        try output?.sync()
        try mayWrite()
        let number = position.file + 1
        output = try File(Disk.join(directory, DataFile.name(number)), O_RDWR | O_CREAT | O_EXCL)
        started.append(number)
        Disk.syncDirectory(directory)
        position = Location(file: number, offset: 0)
        try put(DataFile.header(repository: repository, number: number))
    }

    func flush() throws {
        guard !buffer.isEmpty, let output else { return }
        try mayWrite()
        if let limit = failAfterBytes, bytesWritten > limit {
            try output.write(buffer.prefix(buffer.count / 2))
            throw BackupError("Simulated disconnect", code: EIO)
        }
        try output.write(buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    private func put(_ data: Data) throws {
        buffer.append(data)
        position.offset += Int64(data.count)
        bytesWritten += Int64(data.count)
        if buffer.count >= 8 << 20 { try flush() }
    }
}

/// Reads records back, checking every one of them.
final class DataReader {
    /// Where data is that isn't on the share yet: everything from `start` on. It has the same
    /// location there as it will have on the share.
    struct Waiting { var directory: String; var start: Location }

    private struct Source: Hashable { var file: Int; var isWaiting: Bool }

    private let directory: String
    private let cipher: Cipher
    private let waiting: Waiting?
    private let isOffline: Bool
    private var open: [Source: File] = [:]
    private var window = Data()
    private var windowStart = Location(file: 0, offset: 0)
    private var windowIsWaiting = false
    private lazy var copies = waiting.flatMap { WaitingCopies($0.directory) }
    private var lastEnd = Location(file: 0, offset: 0)
    private static let readAhead = 8 << 20

    init(directory: String, cipher: Cipher, waiting: Waiting? = nil, isOffline: Bool = false) {
        self.directory = directory
        self.cipher = cipher
        self.waiting = waiting
        self.isOffline = isOffline
    }

    /// Whether this is on this Mac, and not on the share yet.
    func isWaiting(_ l: Location) -> Bool {
        guard let start = waiting?.start else { return false }
        return l.file > start.file || (l.file == start.file && l.offset >= start.offset)
    }

    /// Whether this can be read without the drive.
    func isHere(_ o: Catalog.Object) -> Bool { isWaiting(o.location) || copies?.contains(o.hash) ?? false }

    /// The contents of an object, from wherever it is.
    func contents(of o: Catalog.Object) throws -> Data {
        if isOffline, !isWaiting(o.location), let (header, payload) = try copies?.record(o.hash) {
            guard let content = try? cipher.unpack(header, payload) else { throw BackupError("Damaged data in the copy on this Mac") }
            return content
        }
        let (header, content, _) = try record(at: o.location, expecting: .object)
        guard header.hash == o.hash else { throw BackupError("The data on the share isn't what the catalog expects") }
        return content
    }

    private func file(_ number: Int, waiting isWaiting: Bool = false) throws -> File {
        let source = Source(file: number, isWaiting: isWaiting)
        if let f = open[source] { return f }
        if open.count >= 16 { open.removeAll() }
        let name = DataFile.name(number)
        // It may have been copied to the share since we started, and then it is there.
        let here = isWaiting ? waiting.map { Disk.join($0.directory, name) } : nil
        let f: File
        if let here, Disk.exists(here) { f = try File(here, O_RDONLY) } else {
            if isOffline { throw BackupError("this is only on the backup drive, which isn't connected") }
            f = try File(Disk.join(directory, name), O_RDONLY)
        }
        // Check what is really on the share, not what this Mac remembers writing.
        _ = fcntl(f.fd, F_NOCACHE, 1)
        open[source] = f
        return f
    }

    /// Reads ahead when reads follow each other, so restoring many small files doesn't turn
    /// into one network request per file.
    func bytes(at location: Location, count: Int) throws -> Data {
        defer { lastEnd = Location(file: location.file, offset: location.offset + Int64(count)) }
        let isWaiting = isWaiting(location)
        if windowStart.file == location.file, windowIsWaiting == isWaiting, location.offset >= windowStart.offset,
            location.offset + Int64(count) <= windowStart.offset + Int64(window.count) {
            let from = Int(location.offset - windowStart.offset)
            return window.subdata(in: from..<from + count)
        }
        let gap = location.offset - lastEnd.offset
        let sequential = location.file == lastEnd.file && gap >= 0 && gap < 1 << 20
        let data = try file(location.file, waiting: isWaiting).read(at: location.offset, count: sequential ? max(count, Self.readAhead) : count)
        guard data.count >= count else {
            throw BackupError("\(DataFile.name(location.file)) ends too early, at \(location.offset + Int64(data.count))")
        }
        guard sequential else { return data }
        window = data
        windowStart = location
        windowIsWaiting = isWaiting
        return data.subdata(in: 0..<count)
    }

    func record(at location: Location, expecting type: RecordType) throws -> (header: RecordHeader, content: Data, payload: Data) {
        let place = "\(DataFile.name(location.file)) at \(location.offset)"
        guard let header = RecordHeader(try bytes(at: location, count: RecordHeader.size)), header.type == type
        else { throw BackupError("Damaged record in \(place)") }
        // The header can be made without the key. A list has one large item at most, and this is a file of 200 TB.
        guard header.storedLength < 1 << 29, header.rawLength < 1 << 29 else { throw BackupError("Damaged record in \(place)") }
        let payload = try bytes(at: Location(file: location.file, offset: location.offset + Int64(RecordHeader.size)),
                                count: Int(header.storedLength))
        guard let content = try? cipher.unpack(header, payload) else { throw BackupError("Damaged data in \(place)") }
        return (header, content, payload)
    }

    /// The last complete commit in a data file, looking no further back than `floor`.
    func lastTrailer(file number: Int, repository: UUID, floor: Int64 = 0) throws -> Trailer? {
        let f = try file(number)
        let size = try f.size()
        var end = size
        let step: Int64 = 8 << 20
        while end - floor >= Int64(Trailer.size) {
            let start = max(floor, end - step)
            let block = try f.read(at: start, count: Int(end - start))
            var upper = block.endIndex
            while let hit = block.range(of: Trailer.magic, options: .backwards, in: 0..<upper) {
                let offset = start + Int64(hit.lowerBound)
                if hit.lowerBound + Trailer.size <= block.count,
                    let t = Trailer(block.subdata(in: hit.lowerBound..<hit.lowerBound + Trailer.size),
                                    repository: repository, at: offset) {
                    return t
                }
                upper = hit.upperBound - 1
            }
            if start == floor { break }
            end = start + Int64(Trailer.size) - 1  // overlap, for a trailer across the boundary
        }
        return nil
    }

    func size(of number: Int) throws -> Int64 { try file(number).size() }
}

/// Reads for a long time without the lock. When another computer cleans up meanwhile, much is in
/// another place, and this Mac first has to hear that from the share.
final class FollowingReader {
    let repo: Repository
    private var reader: DataReader
    private var known: Catalog.Head
    /// What was on the share when we last looked, so that every damaged item doesn't look again.
    private var seen: [String] = []
    private var looked = Date.distantPast
    private var isBehind = false

    init(_ repo: Repository) throws {
        self.repo = repo
        reader = repo.reader
        known = try repo.catalog.head()
    }

    /// `body` has to look up in the catalog where to read, because that can be another place the next
    /// time. What fails the third time is really damaged.
    func reading<T>(_ body: (DataReader) throws -> T) throws -> T {
        for _ in 0..<2 {
            do { return try body(reader) } catch let error as BackupError where [nil, ENOENT, ESTALE].contains(error.code) {
                guard try hasMoved(isMissing: error.code != nil) else { throw error }
            }
        }
        return try body(reader)
    }

    private func hasMoved(isMissing: Bool) throws -> Bool {
        var isUnsure = false
        let files = ((try? Disk.list(repo.directory)) ?? []).filter { DataFile.number($0) != nil }
        if !repo.isOffline, files != seen || Date().timeIntervalSince(looked) > 10 {
            isBehind = (try? repo.isBehind(isMissing: isMissing)) ?? false
            // When it fails, another cleanup can have come in between.
            do { _ = try repo.followTheShare() } catch { isUnsure = true }
            (seen, looked) = (files, Date())
        }
        // Also when somebody else on this Mac looked.
        let head = try repo.catalog.head()
        if head != known {
            (known, reader) = (head, repo.reader)
            return true
        }
        if isBehind { throw Repository.BehindTheShare() }
        return isUnsure
    }
}
