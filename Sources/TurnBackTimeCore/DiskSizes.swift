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

    private let rules: FolderRules
    private let skipRegenerable: Bool
    /// Folders that aren't looked into, because macOS would ask the user about them.
    private let avoid: (String) -> Bool

    public init(exclude: [String], skipRegenerable: Bool, useGitignore: Bool = false, avoid: @escaping (String) -> Bool = { _ in false }) {
        rules = FolderRules(exclude: exclude, skipRegenerable: skipRegenerable, useGitignore: useGitignore)
        self.skipRegenerable = skipRegenerable
        self.avoid = avoid
    }

    /// Nil when the folder can't be read.
    public func contents(of folder: String) -> Contents? { contents(of: folder, rules)?.0 }

    /// With the rules for the folders in it.
    private func contents(of folder: String, _ rules: FolderRules) -> (Contents, FolderRules)? {
        guard let names = try? Disk.list(folder), let here = try? Disk.status(folder) else { return nil }
        var result = Contents()
        let siblings = Set(names), rules = rules.reading(folder, names: siblings)
        for name in names {
            let path = Disk.join(folder, name)
            guard let s = try? Disk.status(path), !s.isCloudOnly else { continue }
            let isFolder = s.kind == S_IFDIR
            guard isFolder || s.kind == S_IFREG else { continue }
            let isExcluded = rules.leavesOut(name, at: path, isFolder: isFolder) != nil
            if !isFolder {
                if !isExcluded { result.files.bytes += s.st_size }
            } else if isExcluded || s.st_dev != here.st_dev || !avoid(path) && skipRegenerable && Regenerable.matches(name, at: path, siblings: siblings) {
                result.excluded.append(path)
            } else {
                result.folders.append(path)
            }
        }
        return (result, rules)
    }

    /// Adds up everything in a folder. `found` gets the folders in it, down to `depth` levels, as soon
    /// as they are known, and the folder itself last. Nil when it was cancelled. Without a source that
    /// it is in, the folder counts as one itself.
    @discardableResult
    public func measure(_ folder: String, in source: String? = nil, depth: Int, cancelled: () -> Bool, found: (String, Size) -> Void) -> Size? {
        measure(folder, source.map { rules.inside(folder, of: $0) } ?? rules, depth: depth, cancelled: cancelled, found: found)
    }

    private func measure(_ folder: String, _ rules: FolderRules, depth: Int, cancelled: () -> Bool, found: (String, Size) -> Void) -> Size? {
        if cancelled() { return nil }
        var size = Size()
        if avoid(folder) { size.isComplete = false } else if let (contents, rules) = contents(of: folder, rules) {
            size = contents.files
            if depth > 0 { contents.excluded.forEach { found($0, Size(isExcluded: true)) } }
            for path in contents.folders {
                guard let inside = autoreleasepool(invoking: {
                    measure(path, rules.inside((path as NSString).lastPathComponent, at: path), depth: depth - 1, cancelled: cancelled, found: found)
                }) else { return nil }
                size += inside
            }
        } else { size.isComplete = false }
        if depth >= 0 { found(folder, size) }
        return size
    }
}
