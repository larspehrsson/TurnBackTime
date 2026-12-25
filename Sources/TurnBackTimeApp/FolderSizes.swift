import SwiftUI
import TurnBackTimeCore

/// The sizes of the folders in the folder picker. They are measured in the background, and appear
/// when they are known.
final class FolderSizes: ObservableObject {
    struct Rules: Equatable {
        var exclude: [String]
        var skipRegenerable: Bool
        var useGitignore: Bool
        /// What is in the backup already. macOS has nothing to ask about it any more.
        var sources: [String]

        init(_ config: BackupConfig) { (exclude, skipRegenerable, useGitignore, sources) = (config.exclude, config.skipRegenerable, config.useGitignore, config.sources) }
    }

    @Published private(set) var known: [String: DiskSizes.Size] = [:]
    private let rules: Rules
    private let home: String
    private let seesEverything: Bool
    private let made = Date()
    /// Where someone looked, so macOS has asked already if it wanted to.
    private var opened: Set<String> = []
    /// What the home folder is made of. It isn't measured in one go, so that what is in it is known earlier.
    private var parts: (files: DiskSizes.Size, folders: [String])?
    private var working: [String: Operation] = [:]
    private let queue = OperationQueue()
    /// Found, but not shown yet. Showing thousands one by one would keep the window busy.
    private let lock = NSLock()
    private var found: [String: DiskSizes.Size] = [:]
    private var isShowing = false
    /// How deep in a measured folder the sizes are kept. Deeper ones are measured when they are looked at.
    private static let depth = 3

    init(_ rules: Rules, home: String = NSHomeDirectory(), seesEverything: Bool = FolderSizes.hasFullDiskAccess) {
        (self.rules, self.home, self.seesEverything) = (rules, home, seesEverything)
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .utility
    }

    deinit { queue.cancelAllOperations() }

    private static var last: FolderSizes?
    /// The same one for a while, so that nothing is measured again after looking at another page.
    static func current(for config: BackupConfig) -> FolderSizes {
        let rules = Rules(config)
        if let last, last.rules == rules, last.made > Date() - 600 { return last }
        let new = FolderSizes(rules)
        last = new
        return new
    }

    /// Only a program with that permission can read this file. macOS doesn't ask about it.
    static var hasFullDiskAccess: Bool {
        let file = open(NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        if file >= 0 { close(file) }
        return file >= 0
    }

    // MARK: What macOS asks about

    private static let asked: Set<String> = ["Desktop", "Documents", "Downloads", "Library/Containers", "Library/Group Containers", "Library/Daemon Containers",
                                             "Library/Mobile Documents", "Library/CloudStorage", "Library/Calendars", "Library/Reminders",
                                             "Library/Application Support/AddressBook", "Library/Application Support/FileProvider", "Music/Music"]
    private static let askedKinds: Set<String> = ["photoslibrary", "musiclibrary", "tvlibrary", "migratedphotolibrary"]

    /// Whether looking into this folder could make macOS ask the user something. That may only happen
    /// when they open it themselves, not when they open a folder that it is in.
    private static func asks(_ path: String, home: String, opened: Set<String>, sources: [String]) -> Bool {
        let isAsked = path.hasPrefix(home + "/") ? asked.contains(String(path.dropFirst(home.count + 1))) || askedKinds.contains((path as NSString).pathExtension)
            : path.hasPrefix("/Volumes/")
        return isAsked && !opened.contains(path) && !sources.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    // MARK: Measuring

    /// The size, or nil when it isn't known yet.
    func size(of path: String) -> DiskSizes.Size? {
        guard path == home, let parts else {
            var folder = path
            while folder.count > 1 {
                if known[folder]?.isExcluded == true { return known[folder] }  // with everything in it
                folder = (folder as NSString).deletingLastPathComponent
            }
            return known[path]
        }
        var sum = parts.files
        for f in parts.folders { guard let size = known[f] else { return nil }; sum += size }
        return sum
    }

    /// Measures a folder that is shown now. `isOpen` says that the user looks into it.
    func look(at path: String, isOpen: Bool = false) {
        if isOpen, opened.insert(path).inserted, known[path]?.isComplete == false { known[path] = nil }
        if path == home { return lookAtHome() }
        guard size(of: path) == nil, !isComing(path) else { return }
        measure(path)
    }

    /// Whether it is part of something that is being measured.
    private func isComing(_ path: String) -> Bool {
        working.keys.contains { path == $0 || path.hasPrefix($0 + "/") && path.dropFirst($0.count + 1).split(separator: "/").count <= Self.depth }
    }

    private func lookAtHome() {
        if let parts { return parts.folders.forEach { look(at: $0) } }
        guard working[home] == nil else { return }
        let disk = disk(), home = home
        run(home) { [weak self] operation in
            let contents = disk.contents(of: home)
            DispatchQueue.main.async {
                guard let self, self.isDone(operation, home) else { return }
                contents?.excluded.forEach { self.known[$0] = .init(isExcluded: true) }
                self.parts = contents.map { ($0.files, $0.folders) } ?? (.init(isComplete: false), [])
                contents?.folders.forEach { self.look(at: $0) }
            }
        }
    }

    private func disk() -> DiskSizes {
        let home = home, opened = opened, sources = rules.sources
        return DiskSizes(exclude: rules.exclude, skipRegenerable: rules.skipRegenerable, useGitignore: rules.useGitignore,
                         avoid: seesEverything ? { _ in false } : { Self.asks($0, home: home, opened: opened, sources: sources) })
    }

    private func measure(_ path: String) {
        // As far as the exclusions go, it is what it would be in the backup.
        let source = rules.sources.first { path.hasPrefix($0 + "/") }, disk = disk()
        run(path) { [weak self] operation in
            disk.measure(path, in: source, depth: Self.depth, cancelled: { operation.isCancelled }) { self?.add($0, $1) }
            DispatchQueue.main.async { if self?.isDone(operation, path) == true { self?.show() } }
        }
    }

    private func run(_ path: String, _ work: @escaping (Operation) -> Void) {
        let operation = BlockOperation()
        operation.addExecutionBlock { [unowned operation] in if !operation.isCancelled { work(operation) } }
        // What someone just opened first, and what they probably don't look at last.
        operation.queuePriority = (path as NSString).deletingLastPathComponent != home ? .veryHigh : rules.sources.contains(path) ? .high
            : (path as NSString).lastPathComponent.hasPrefix(".") ? .veryLow : path == home + "/Library" ? .low : .normal
        working[path] = operation
        queue.addOperation(operation)
    }

    /// False when it was stopped. The same folder can be measured again by then.
    private func isDone(_ operation: Operation, _ path: String) -> Bool {
        guard working[path] === operation else { return false }
        working[path] = nil
        return true
    }

    private func add(_ path: String, _ size: DiskSizes.Size) {
        lock.lock()
        defer { lock.unlock() }
        found[path] = size
        if isShowing { return }
        isShowing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.show() }
    }

    private func show() {
        lock.lock()
        let new = found
        found = [:]
        isShowing = false
        lock.unlock()
        if !new.isEmpty { known.merge(new) { $1 } }
    }

    /// When nobody looks any more. What is known stays.
    func stop() {
        queue.cancelAllOperations()
        working = [:]
    }
}
