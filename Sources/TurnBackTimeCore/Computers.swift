import Foundation

// Several computers in one backup.
//
// Each computer has its own root folder, settings and runs. Contents are shared: something that
// is on the drive already is never stored again, whoever stored it. The first computer has root 0,
// which is also what a backup from before this looks like.

/// A computer that backs up to this backup.
public struct Computer: Codable, Identifiable, Equatable {
    public var id: Int64
    /// Which Mac this is now. Empty when that isn't known.
    var machine: String
    public var name: String
    var root: Int64
    /// Its settings, for cleaning up after it and for replacing it.
    public var config: BackupConfig

    static let first = Computer(id: 1, machine: "", name: "", root: 0, config: BackupConfig(name: "", destination: "", sources: []))
}

/// What this Mac becomes in a backup that exists already.
public enum Role {
    /// The computer that is in it, if there is only one.
    case only
    /// Itself, if it is in it already. Otherwise this throws `ChooseComputer`.
    case ask
    /// Goes on as one of the computers, which this Mac replaces.
    case continuing(Int64)
    /// One more computer, with these folders.
    case new(sources: [String], excludedPaths: [String] = [], followLinks: Bool = false)
}

public struct ChooseComputer: Error, CustomStringConvertible, LocalizedError {
    public var computers: [Computer]
    public var description: String { "This backup is used by: \(computers.map(\.name).joined(separator: ", "))" }
    public var errorDescription: String? { description }
}

/// This Mac isn't one of the computers in the backup, so nothing in there is its own.
public struct NoPlace: Error, CustomStringConvertible, LocalizedError {
    public var description: String
    public var errorDescription: String? { description }
}

/// What was chosen, until the first backup makes it so.
enum Claim: Equatable {
    case new
    case place(Int64)
}

extension Home {
    private func claimPath(_ name: String) -> String { folder(name) + "/claim" }

    func claim(_ name: String) -> Claim? {
        guard let text = FileManager.default.contents(atPath: claimPath(name)).map({ String(decoding: $0, as: UTF8.self) }) else { return nil }
        return text == "new" ? .new : Int64(text).map { .place($0) }
    }

    func setClaim(_ claim: Claim?, _ name: String) {
        switch claim {
        case nil: unlink(claimPath(name))
        case .new: try? Disk.writeAtomically(Data("new".utf8), to: claimPath(name))
        case .place(let id): try? Disk.writeAtomically(Data(String(id).utf8), to: claimPath(name))
        }
    }

    private func placePath(_ name: String) -> String { folder(name) + "/place" }

    /// Which computer this Mac was at its last backup. Somebody else can be that one now.
    func lastPlace(_ name: String) -> Int64? {
        if let data = FileManager.default.contents(atPath: placePath(name)) { return Int64(String(decoding: data, as: UTF8.self)) }
        return activities(name).last { $0.run != nil }?.run?.computer  // from before this was written down
    }

    func setLastPlace(_ id: Int64?, _ name: String) {
        guard let id else { unlink(placePath(name)); return }
        let data = Data(String(id).utf8)
        if FileManager.default.contents(atPath: placePath(name)) != data { try? Disk.writeAtomically(data, to: placePath(name)) }
    }

    /// What others see this Mac as.
    var computerName: String {
        isStandard ? Host.current().localizedName ?? ProcessInfo.processInfo.hostName : (path as NSString).lastPathComponent
    }
}

extension Repository {
    /// All computers in this backup. Empty when that was never written down, so there is one.
    public func computers() throws -> [Computer] {
        let all = try catalog.computers()
        // Not written down, and it isn't this Mac.
        guard all.isEmpty, home.claim(config.name) == .new, try catalog.head().sequence > 0 else { return all }
        var first = Computer.first
        first.name = config.name
        return [first]
    }

    /// The computers in this backup besides this Mac.
    public func others() throws -> [Computer] {
        let mine = try currentPlace()?.id
        return try computers().filter { $0.id != mine }
    }

    /// This Mac's place, as far as that is decided. Nil when it has none yet, or lost it.
    public func currentPlace() throws -> Computer? {
        let all = try catalog.computers(), claim = home.claim(config.name), machine = try home.machineID()
        // If that one is gone, this Mac has its folders, which don't belong in any other place.
        if case .place(let id) = claim { return all.first { $0.id == id } }
        if let c = all.first(where: { $0.machine == machine }) { return c }
        if claim == .new { return nil }
        if all.isEmpty { return Computer(id: 1, machine: machine, name: home.computerName, root: 0, config: config) }
        // Added by another computer, which couldn't know who we are. Not for a Mac that was another one.
        guard let first = all.first(where: { $0.machine.isEmpty }), home.lastPlace(config.name) ?? first.id == first.id else { return nil }
        return first
    }

    /// Why this Mac has no files of its own in the backup. Nil when it can have them.
    public func noPlace() throws -> NoPlace? {
        guard try currentPlace() == nil else { return nil }
        return switch home.claim(config.name) {
        case .new: NoPlace(description: "This Mac has no backup in “\(config.name)” yet")
        case .place: NoPlace(description: "The computer that this Mac was going to replace isn't in “\(config.name)” any more")
        case nil: NoPlace(description: "Another Mac took over this Mac's place in “\(config.name)”")
        }
    }

    /// The folders that whoever is shown backs up.
    public var shownSources: [String] {
        guard viewing != nil, let c = try? shown() else { return config.sources }
        return c.config.sources
    }

    /// The backups in a folder, or the folder itself when it is one.
    public static func backups(at path: String) -> [String] {
        path.hasSuffix(".turnbacktime") && Disk.exists(Disk.join(path, RepositoryInfo.fileName)) ? [path] : backups(in: path)
    }

    /// The backups in a folder.
    public static func backups(in folder: String) -> [String] {
        ((try? Disk.list(folder)) ?? []).filter { $0.hasSuffix(".turnbacktime") && Disk.exists(Disk.join(Disk.join(folder, $0), RepositoryInfo.fileName)) }
            .map { Disk.join(folder, $0) }
    }

    /// Whose files are shown. Nil when that is this Mac, and it has none.
    func shown() throws -> Computer? {
        guard let viewing else { return try currentPlace() }
        guard let c = try computers().first(where: { $0.id == viewing }) else { throw BackupError("That computer isn't in “\(config.name)” any more") }
        return c
    }

    /// Writes down which computer this is and what its settings are now, if that changed.
    func takePlace() throws -> Computer {
        let machine = try home.machineID()
        var place: Computer
        if let known = try currentPlace() { place = known } else {
            if home.claim(config.name) != .new, let why = try noPlace() {
                let waiting = try bytesToMerge().map { "\(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)) of new versions is only on this Mac: restore what you need of it before you remove the backup. " }
                throw BackupError("\(why). \(waiting ?? "")To add this Mac again, remove “\(config.name)” from this Mac, without deleting the backup itself, and then add it again as an existing backup")
            }
            // The first computer may never have been written down.
            if try catalog.computers().isEmpty { try catalog.put(Computer(id: 1, machine: "", name: try firstName(), root: 0, config: try firstConfig())) }
            // Never a number that somebody had before: a Mac that was going to replace that one would
            // take this place. Every computer joins with a commit, so none had a higher one than that.
            let id = try max(catalog.computers().map(\.id).max()!, catalog.head().sequence) + 1
            place = Computer(id: id, machine: machine, name: "", root: try catalog.addNode(parent: Catalog.aboveRoots, name: "computer \(id)"), config: config)
            // Before the first list with two computers, so that no older program can miss it.
            if info.format < 2 {
                info = try readOurInfo()  // the password can have been changed since
                info.format = 2
                try Disk.writeAtomically(JSON.encoder(pretty: true).encode(info), to: Disk.join(directory, RepositoryInfo.fileName))
            }
        }
        let others = try catalog.computers().filter { $0.id != place.id }
        for var other in others where other.machine == machine {  // it was that one before
            other.machine = "replaced-\(other.id)"
            try catalog.put(other)
        }
        let known = try catalog.computers().first { $0.id == place.id }
        place.machine = machine
        place.name = home.computerName
        let names = others.map(\.name)
        if names.contains(place.name) { place.name = (2...).lazy.map { "\(place.name) (\($0))" }.first { !names.contains($0) }! }
        place.config = config
        if place != known { try catalog.put(place) }
        return place
    }

    private func firstConfig() throws -> BackupConfig {
        guard let data = FileManager.default.contents(atPath: Disk.join(directory, Self.settingsName)) else { return config }
        return try JSON.decoder().decode(BackupConfig.self, from: cipher.openSettings(data))
    }

    private func firstName() throws -> String { try firstConfig().name }

    /// Decides what this Mac is in a backup that was just connected. The next backup writes it down.
    func take(_ role: Role) throws -> Repository {
        let all = try catalog.computers()
        var new = config
        switch role {
        case .only:
            guard all.count < 2 else { throw ChooseComputer(computers: all) }
            if let only = all.first { return try take(.continuing(only.id)) }
            return self
        case .ask:
            let machine = try home.machineID()
            if let same = all.first(where: { $0.machine == machine }) { return try take(.continuing(same.id)) }
            guard all.isEmpty else { throw ChooseComputer(computers: all) }
            // From before computers were written down. There is one, called like the backup.
            guard try catalog.head().sequence > 0 else { return self }
            var first = Computer.first
            (first.name, first.config) = (config.name, config)
            throw ChooseComputer(computers: [first])
        case .continuing(1) where all.isEmpty:
            return self
        case .continuing(let id):
            guard let c = all.first(where: { $0.id == id }) else { throw BackupError("There is no computer \(id) in this backup") }
            new = c.config
            (new.schedule, new.cleanupSchedule) = (nil, nil)  // turned on by the user, on the Mac it is for
            home.setClaim(.place(id), config.name)
        case .new(let sources, let excludedPaths, let followLinks):
            new = BackupConfig(name: config.name, destination: config.destination, sources: sources, excludedPaths: excludedPaths, followLinks: followLinks)
            home.setClaim(.new, config.name)
        }
        new.name = config.name
        new.destination = config.destination
        new.share = config.share
        try home.save(new)
        return try Repository(new, home: home)
    }

    /// Deletes this Mac's files from a backup that others use too, and forgets the backup here.
    /// Returns what is left in the folder if the others turn out to be gone, like `deleteEverything`.
    @discardableResult
    public func leave(log: (String) -> Void = { _ in }) throws -> [String] {
        if let why = try noPlace() { throw BackupError("\(why), so there is nothing of it to delete. Only remove the backup from this Mac") }
        guard let place = try currentPlace(), try !others().isEmpty else { throw BackupError("No other computer uses this backup") }
        if try catalog.computers().contains(where: { $0.id == place.id }) { _ = try cleanup(removing: place, log: log) }
        // That also caught up with the share. The others may have left before us.
        if try catalog.computers().isEmpty { return try deleteEverything() }
        home.keys.delete(info.id.uuidString)
        if let share = config.share { home.dropNetworkPassword(for: share, usedBy: config.name) }
        try forget()
        return []
    }
}
