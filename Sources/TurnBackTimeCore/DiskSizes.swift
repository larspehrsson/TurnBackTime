import Foundation

/// How much is in the folders of this Mac, counted as a backup would: without what is excluded.
public struct DiskSizes {
    public struct Size: Equatable {
        public var bytes: Int64 = 0
        /// False when something in it wasn't looked at.
        public var isComplete = true
        /// A backup leaves this folder out.
        public var isExcluded = false

        public init(bytes: Int64 = 0, isComplete: Bool = true, isExcluded: Bool = false) { (self.bytes, self.isComplete, self.isExcluded) = (bytes, isComplete, isExcluded) }

        public static func += (a: inout Size, b: Size) {
            a.bytes += b.bytes
            a.isComplete = a.isComplete && b.isComplete
        }
    }

    /// Everything that is in one folder, and nothing deeper.
    public struct Contents {
        public var files = Size()
        public var folders: [String] = []
        public var excluded: [String] = []
    }

    private let patterns: ExcludePatterns
    private let skipRegenerable: Bool
    /// Folders that aren't looked into, because macOS would ask the user about them.
    private let avoid: (String) -> Bool

    public init(exclude: [String], skipRegenerable: Bool, avoid: @escaping (String) -> Bool = { _ in false }) {
        patterns = ExcludePatterns(exclude)
        self.skipRegenerable = skipRegenerable
        self.avoid = avoid
    }

    /// `relative` is the path as the patterns see it. Nil when the folder can't be read.
    public func contents(of folder: String, relative: String = "") -> Contents? {
        guard let names = try? Disk.list(folder), let here = try? Disk.status(folder) else { return nil }
        var result = Contents()
        let siblings = Set(names)
        for name in names {
            let path = Disk.join(folder, name)
            guard let s = try? Disk.status(path), !s.isCloudOnly else { continue }
            let isFolder = s.kind == S_IFDIR
            guard isFolder || s.kind == S_IFREG else { continue }
            let isExcluded = patterns.excludes(relative.isEmpty ? name : relative + "/" + name, isFolder: isFolder)
            if !isFolder {
                if !isExcluded { result.files.bytes += s.st_size }
            } else if isExcluded || s.st_dev != here.st_dev || !avoid(path) && skipRegenerable && Regenerable.matches(name, at: path, siblings: siblings) {
                result.excluded.append(path)
            } else {
                result.folders.append(path)
            }
        }
        return result
    }

    /// Adds up everything in a folder. `found` gets the folders in it, down to `depth` levels, as soon
    /// as they are known, and the folder itself last. Nil when it was cancelled.
    @discardableResult
    public func measure(_ folder: String, relative: String = "", depth: Int, cancelled: () -> Bool, found: (String, Size) -> Void) -> Size? {
        if cancelled() { return nil }
        var size = Size()
        if avoid(folder) { size.isComplete = false } else if let contents = contents(of: folder, relative: relative) {
            size = contents.files
            if depth > 0 { contents.excluded.forEach { found($0, Size(isExcluded: true)) } }
            for path in contents.folders {
                let name = (path as NSString).lastPathComponent
                guard let inside = autoreleasepool(invoking: {
                    measure(path, relative: relative.isEmpty ? name : relative + "/" + name, depth: depth - 1, cancelled: cancelled, found: found)
                }) else { return nil }
                size += inside
            }
        } else { size.isComplete = false }
        if depth >= 0 { found(folder, size) }
        return size
    }
}
