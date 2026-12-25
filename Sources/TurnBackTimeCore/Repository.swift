import CryptoKit
import Foundation

/// Some of the lists on the share are damaged, and nothing was changed.
public struct ListsUnreadable: Error, CustomStringConvertible, LocalizedError {
    public var reason: String
    var backup: String
    /// Another computer may still have everything.
    var isShared = false
    public var description: String {
        "The lists on the share can't be read (\(reason)). \(isShared ? "First run this on the other computers that use this backup, because they may be able to repair it: turnback verify --repair. If that doesn't help, go" : "To go") on with what is still good\(isShared ? "" : ", run"): turnback rebuild --backup \"\(backup)\""
    }
    public var errorDescription: String? { description }
}

/// One backup: its settings, its catalog on this Mac, and its data files on the share.
public final class Repository {
    public let config: BackupConfig
    let home: Home
    let catalog: Catalog
    /// Where the backup is right now. A network drive can show up in another place than last time.
    private(set) var directory: String
    /// This Mac's place in the backup, while writing.
    var me = Computer.first
    var info: RepositoryInfo
    private(set) var cipher = Cipher.none
    /// Working without the drive: what is new goes to `waitingFolder` on this Mac.
    private(set) var isOffline = false
    /// Things the user should know about what was waiting, or couldn't be read.
    public internal(set) var warnings: [String] = []

    static let catalogName = "catalog"
    static let settingsName = "settings.json"
    static let lockName = "lock"

    /// How often a long backup saves its progress.
    var commitBytes: Int64 = 1 << 30
    var commitSeconds: TimeInterval = 300
    var maxFileSize: Int64 = 1 << 30
    var catalogCopyInterval: TimeInterval = 24 * 3600

    // For tests: stop at the worst possible moments.
    var failAfterBytes: Int64?
    var failBeforeLocalCommit = false
    var failAfterCopying: Int64?
    var failBeforeForgettingCopied = false
    var failAfterMerging = false
    /// As if it fell asleep between looking at the lock and writing.
    var ignoresLostLock = false
    /// Called between opening the backup and taking the lock.
    var openedShare: () -> Void = {}
    /// Called when it has just made sure that it has the lock.
    var lookedAtLock: () -> Void = {}
    /// Whether the disk leaves less room for what waits here than the settings do.
    var isDiskFull = false
    /// For tests: how far the clock of this Mac is ahead.
    static var clockAheadForTests = 0.0
    /// For tests: how much still fits on this Mac.
    var roomForTests: Int64?
    /// For tests: the disk of this Mac, so that they don't depend on how full it really is.
    static var diskForTests: (free: Int64, total: Int64)?

    private(set) var writer: DataWriter?
    private var listBuffer = Data()
    private var lists: [(place: Location, hash: String)] = []
    private let encoder = JSON.encoder()
    private var localLock: File?
    private var lockToken: String?
    private var lockTimer: DispatchSourceTimer?
    private let lockQueue = DispatchQueue(label: "turnbacktime.lock")
    private(set) var tookOver = false
    /// Whether there was a commit since we have the lock.
    private var hasSaved = false
    /// How often a computer shows that it is at work, and when others may go on without it.
    var lockBeat: TimeInterval = 60
    var lockExpires: TimeInterval = 15 * 60
    /// Which Mac this really is.
    var hardware = Home.hardware
    /// How often a repair looks whether it can begin.
    var repairWait: TimeInterval = 5
    /// The same for `lookForNew`, which gives up after ten times.
    var busyWait: TimeInterval = 0.5

    /// Whose files are shown and restored. Nil for this Mac.
    public var viewing: Int64?

    // MARK: Creating and opening

    /// With a password, everything on the share is encrypted. Without that password the backup
    /// can't be read on another Mac, by anyone.
    public static func create(_ config: BackupConfig, password: String?, home: Home = Home(),
                              iterations: Int? = nil) throws -> Repository {
        try config.validate()
        guard !Disk.exists(home.configPath(config.name)) else { throw BackupError("There already is a backup called \"\(config.name)\"") }
        let parent = (config.destination as NSString).deletingLastPathComponent
        guard Disk.exists(parent) else { throw BackupError("\(parent) doesn't exist. Is the network drive connected?") }
        guard !Disk.exists(config.destination) else {
            throw BackupError("\(config.destination) already exists. Use \"connect\" to continue an existing backup")
        }
        if let password, password.isEmpty { throw BackupError("The password can't be empty") }
        var info = RepositoryInfo(format: RepositoryInfo.currentFormat, id: UUID(), created: Date(), encryption: "none")
        var cipher = Cipher.none
        if let password {
            let master = SymmetricKey(size: .bits256)
            info.encryption = "aes-256-gcm"
            info.lockedKey = try LockedKey.lock(master, password: password, repository: info.id, iterations: iterations ?? LockedKey.defaultIterations)
            cipher = Cipher(master: master, repository: info.id)
            try home.keys.save(master, for: info.id, name: config.name)
        }
        guard mkdir(config.destination, 0o700) == 0 else { throw BackupError.posix("Can't create", config.destination) }
        forgetWhatItWas(home, config.name)
        do {
            try Disk.writeAtomically(JSON.encoder(pretty: true).encode(info), to: Disk.join(config.destination, RepositoryInfo.fileName))
            try Disk.writeAtomically(cipher.sealSettings(JSON.encoder(pretty: true).encode(config)), to: Disk.join(config.destination, settingsName))
            try home.save(config)
            if cipher.isOn { try rememberEncrypted(info, home: home, name: config.name) }
            // So that another one in its place is noticed from the start.
            try Disk.writeAtomically(JSON.encoder().encode(info), to: home.folder(config.name) + "/repository.json")
        } catch {
            unlink(home.configPath(config.name))
            // Leave nothing half made behind, or trying again would fail. Only what was just
            // written is removed: the folder didn't exist before.
            for name in [RepositoryInfo.fileName, settingsName] {
                for suffix in ["", ".tmp"] { unlink(Disk.join(config.destination, name + suffix)) }
            }
            rmdir(config.destination)
            throw error
        }
        return try Repository(config, home: home)
    }

    /// Sets up this Mac to use a backup that already exists on the share.
    /// Throws `PasswordNeeded` when it is encrypted and no password was given, and
    /// `ChooseComputer` when it isn't clear which of its computers this Mac is.
    /// `share` is how to connect to it later, if that is known better than by looking at what is connected now.
    /// Throws `ListsUnreadable` when it is damaged. With `salvaging`, it goes on with what is still good.
    public static func connect(to destination: String, password: String? = nil, as role: Role = .only, share: NetworkShare? = nil, salvaging: Bool = false, home: Home = Home(),
                               log: (String) -> Void = { _ in }) throws -> Repository {
        let info = try readInfo(destination)
        let cipher = try openCipher(info, password: password, home: home, name: (destination as NSString).lastPathComponent)
        guard let data = FileManager.default.contents(atPath: Disk.join(destination, settingsName)) else {
            throw BackupError("\(destination) doesn't contain a finished TurnBackTime backup")
        }
        var config = try JSON.decoder().decode(BackupConfig.self, from: cipher.openSettings(data))
        config.destination = destination
        config.share = share ?? NetworkShare.containing(destination)
        (config.schedule, config.cleanupSchedule) = (nil, nil)  // turned on by the user, on the Mac it is for
        guard !Disk.exists(home.configPath(config.name)) else { throw BackupError("There already is a backup called \"\(config.name)\" on this Mac") }
        forgetWhatItWas(home, config.name)
        try home.save(config)
        do {
            let repo = try Repository(config, home: home)
            try repo.rebuild(salvaging: salvaging, log: log)
            let result = try repo.take(role)
            result.warnings = repo.warnings
            return result
        } catch {
            // So that connecting can be tried again.
            unlink(home.configPath(config.name))
            home.setClaim(nil, config.name)
            throw error
        }
    }

    public init(_ config: BackupConfig, home: Home = Home()) throws {
        self.config = config
        self.home = home
        directory = config.destination
        info = RepositoryInfo(format: 0, id: UUID(), created: Date(), encryption: "")
        catalog = try Catalog(path: home.catalogPath(config.name))
        putBackAfterCrash()
    }

    public convenience init(named name: String, home: Home = Home()) throws {
        try self.init(home.load(name), home: home)
    }

    deinit { unlock() }

    private static func readInfo(_ directory: String) throws -> RepositoryInfo {
        let data: Data
        do { data = try Disk.read(Disk.join(directory, RepositoryInfo.fileName)) } catch let error as BackupError {
            // The reason tells a backup that isn't there from a drive that doesn't answer.
            throw error.code == ENOENT || error.code == ENOTDIR
                ? BackupError("Can't find the backup at \(directory). Is the network drive connected?", code: ENOENT)
                : BackupError("Can't open the backup at \(directory): \(String(cString: strerror(error.code ?? EIO)))", code: error.code)
        }
        let info = try JSON.decoder().decode(RepositoryInfo.self, from: data)
        guard info.format <= RepositoryInfo.currentFormat, ["none", "aes-256-gcm"].contains(info.encryption) else {
            throw BackupError("This backup needs a newer version of TurnBackTime")
        }
        return info
    }

    private static func openCipher(_ info: RepositoryInfo, password: String?, home: Home, name: String) throws -> Cipher {
        guard info.encryption != "none" else { return .none }
        guard let locked = info.lockedKey else { throw BackupError("The backup's key is missing from \(RepositoryInfo.fileName)") }
        if let password {
            let master = try locked.unlock(password: password, repository: info.id)
            try home.keys.save(master, for: info.id, name: name)
            return Cipher(master: master, repository: info.id)
        }
        guard let master = try home.keys.key(for: info.id) else { throw PasswordNeeded() }
        return Cipher(master: master, repository: info.id)
    }

    /// Connects to the network drive if it isn't there and we know how.
    private func connectShare() throws {
        guard !Disk.exists(Disk.join(directory, RepositoryInfo.fileName)), let share = config.share else { return }
        var point = share.mountPoint
        if point == nil {
            guard let password = try home.networkPassword(for: share) else {
                throw BackupError("\(share.address) isn't connected, and there is no password for it in the Keychain. Enter it in the Connection settings, or connect in Finder")
            }
            point = try share.connect(password: password)
        }
        directory = Disk.join(point!, share.path)
    }

    /// "Permission denied" doesn't say who it was denied to. Only for EACCES, which is what a server
    /// answers: with EPERM it is macOS that doesn't let us, and another user doesn't help.
    private func explainingRefusal<T>(to action: String, _ work: () throws -> T) throws -> T {
        do { return try work() } catch let error as BackupError where error.code == EACCES {
            throw NetworkShare.refusal(to: action, directory, login: config.share) ?? error
        }
    }

    /// Why the backup can't be reached now, for reasons that can pass by themselves: the drive
    /// is off, or this Mac is somewhere else. Other problems, such as a wrong password, come
    /// out when the backup starts.
    func unreachable() -> Error? {
        do { try openShare(); return nil } catch { return isAway(error) ? error : nil }
    }

    /// Whether opening the backup failed because the drive isn't there. If the drive is there
    /// but the backup isn't, something is wrong that waiting doesn't solve.
    func isAway(_ error: Error) -> Bool {
        let code = (error as? BackupError)?.code ?? 0
        if code == EAUTH { return false }
        // After the network is gone, macOS lists the drive as connected for a while, and still
        // knows its folders. Only reading something shows that there is nothing behind it.
        if Self.noAnswer.contains(code) { return true }
        let parent = (directory as NSString).deletingLastPathComponent
        guard let folder = try? Disk.status(parent), (try? Disk.list(parent)) != nil else { return true }
        // A folder left behind in /Volumes isn't a drive.
        if parent.hasPrefix("/Volumes/") && folder.st_dev == (try? Disk.status("/Volumes"))?.st_dev { return true }
        // Nor is one in another place, where the drive was at the last look that went well.
        guard let point = FileManager.default.contents(atPath: mountPointPath).map({ String(decoding: $0, as: UTF8.self) }),
            let real = Disk.resolve(parent), (real + "/").hasPrefix(point + "/") else { return false }
        return Disk.mountPoint(of: real) != point
    }

    /// Where the drive with the backup was connected.
    private var mountPointPath: String { home.folder(config.name) + "/mount-point" }

    /// Whether work on the drive stopped because it went away. A drive with a damaged disk is still there
    /// after such an error, and so is a network drive that is full, for which macOS says ENXIO. Then waiting doesn't solve it.
    func wentAway(_ error: Error) -> Bool {
        if isOffline || !isAway(error) { return false }
        return ![EIO, ENXIO].contains((error as? BackupError)?.code) || (try? Self.readInfo(directory)) == nil
    }

    /// "Device not configured" doesn't tell anybody that the drive is full.
    func explainingFull(_ error: Error) -> Error {
        var disk = statfs()
        guard (error as? BackupError)?.code == ENXIO, !wentAway(error), statfs(directory, &disk) == 0,
            disk.f_bavail < (64 << 20) / UInt64(max(1, disk.f_bsize)) else { return error }
        return BackupError("Can't write to \(directory). Is the drive full?", code: ENOSPC)
    }

    /// What reading from a drive that is gone fails with.
    private static let noAnswer: Set<Int32> = [ETIMEDOUT, ENOTCONN, ENXIO, ENODEV, EIO, ESTALE, ENETDOWN, ENETUNREACH, ENETRESET, EHOSTDOWN, EHOSTUNREACH,
                                               ECONNREFUSED, ECONNRESET, ECONNABORTED, EPIPE, EBADF, EAGAIN, EINTR]

    /// Checks that the share is there and holds a backup we understand and can decrypt.
    func openShare() throws {
        try connectShare()
        let new = try explainingRefusal(to: "read") { try readOurInfo() }
        if new.id != info.id || cipher.isOn != (new.encryption != "none") {
            cipher = try Self.openCipher(new, password: nil, home: home, name: config.name)
        }
        info = new
        isOffline = false
        if cipher.isOn {
            try Self.rememberEncrypted(info, home: home, name: config.name)
        } else if Disk.exists(Self.encryptedMark(home, config.name)) {
            throw BackupError("This backup used to be encrypted, but what is at \(directory) isn't")
        }
        let saved = try JSON.encoder().encode(info)
        if FileManager.default.contents(atPath: savedInfoPath) != saved { try Disk.writeAtomically(saved, to: savedInfoPath) }
        if let point = Disk.mountPoint(of: directory).map({ Data($0.utf8) }), FileManager.default.contents(atPath: mountPointPath) != point {
            try? Disk.writeAtomically(point, to: mountPointPath)
        }
    }

    /// Another backup in the place of ours could be an old one with a weak password, or simply
    /// another drive. Nothing of it may replace what this Mac knows, and nothing may be added to it.
    func readOurInfo() throws -> RepositoryInfo {
        let new = try Self.readInfo(directory)
        let mark = FileManager.default.contents(atPath: Self.encryptedMark(home, config.name)).flatMap { UUID(uuidString: String(decoding: $0, as: UTF8.self)) }
        guard let ours = savedInfo()?.id ?? mark, ours != new.id else { return new }
        throw BackupError("What is at \(directory) is another backup than the one this Mac uses. If you want to use that one, delete “\(config.name)” on this Mac, and add it again as an existing backup")
    }

    /// Left behind when connecting to a backup didn't work out.
    private static func forgetWhatItWas(_ home: Home, _ name: String) {
        unlink(encryptedMark(home, name))
        unlink(home.folder(name) + "/repository.json")
        home.setLastPlace(nil, name)
    }

    /// Is there when the backup is encrypted. Someone replacing it by a plain one must not get our
    /// files unencrypted.
    private static func encryptedMark(_ home: Home, _ name: String) -> String { home.folder(name) + "/encrypted" }

    private static func rememberEncrypted(_ info: RepositoryInfo, home: Home, name: String) throws {
        let mark = encryptedMark(home, name)
        if !Disk.exists(mark) { try Disk.writeAtomically(Data(info.id.uuidString.utf8), to: mark) }
    }

    /// What the backup is, for working without the drive. Its key is as locked here as it is there.
    private var savedInfoPath: String { home.folder(config.name) + "/repository.json" }

    private func savedInfo() -> RepositoryInfo? {
        FileManager.default.contents(atPath: savedInfoPath).flatMap { try? JSON.decoder().decode(RepositoryInfo.self, from: $0) }
    }

    /// Whether a backup can be made without the drive. The first one can't.
    func canWorkOffline() throws -> Bool {
        try config.offline && savedInfo() != nil && catalog.head().sequence > 0
            && home.claim(config.name) == nil && currentPlace() != nil
    }

    private func openOffline() throws {
        guard let saved = savedInfo() else { throw BackupError("The backup drive isn't connected") }
        if saved.id != info.id || cipher.isOn != (saved.encryption != "none") {
            cipher = try Self.openCipher(saved, password: nil, home: home, name: config.name)
        }
        info = saved
        isOffline = true
    }

    /// Without the drive, what waits on this Mac can still be read. `onlyWaiting` says that
    /// nothing else is needed, so there is no reason to look for the drive.
    func openForReading(onlyWaiting: Bool) throws {
        guard try catalog.base() != nil else { return try openShare() }
        if onlyWaiting, savedInfo() != nil { return try openOffline() }
        do { try openShare() } catch {
            guard isAway(error), savedInfo() != nil else { throw error }
            try openOffline()
        }
    }

    /// The same, with its own connection to the catalog: it sees changes while this one still reads the state from before.
    func twin() throws -> Repository {
        let twin = try Repository(config, home: home)
        (twin.directory, twin.info, twin.cipher, twin.isOffline) = (directory, info, cipher, isOffline)
        return twin
    }

    /// Whether the backup is encrypted, as far as this Mac knows. Works without the share.
    public var isEncrypted: Bool { cipher.isOn || Disk.exists(Self.encryptedMark(home, config.name)) }

    /// Unlocks an encrypted backup on this Mac, and remembers the key.
    public func enterPassword(_ password: String) throws {
        let new: RepositoryInfo
        do {
            try connectShare()
            new = try readOurInfo()
        } catch {
            guard isAway(error), let saved = savedInfo() else { throw error }
            new = saved
        }
        cipher = try Self.openCipher(new, password: password, home: home, name: config.name)
        info = new
    }

    /// The data stays as it is: only the lock on its key changes.
    public func changePassword(to password: String, iterations: Int? = nil) throws {
        try openShare()
        guard cipher.isOn, let master = try home.keys.key(for: info.id) else { throw BackupError("This backup isn't encrypted") }
        guard !password.isEmpty else { throw BackupError("The password can't be empty") }
        let key = try LockedKey.lock(master, password: password, repository: info.id, iterations: iterations ?? LockedKey.defaultIterations)
        // That took a while. The first time that a second computer is added, that changes this file too, see `takePlace`.
        defer { unlock() }
        if info.format < 2 { try lock() }
        info = try readOurInfo()
        info.lockedKey = key
        try Disk.writeAtomically(JSON.encoder(pretty: true).encode(info), to: Disk.join(directory, RepositoryInfo.fileName))
    }

    var reader: DataReader {
        let base = (try? catalog.base()) ?? nil
        return DataReader(directory: directory, cipher: cipher,
                          waiting: base.map { .init(directory: waitingFolder, start: $0.end) }, isOffline: isOffline)
    }

    func dataFiles(in folder: String? = nil) throws -> [Int: Int64] {
        let folder = folder ?? directory
        var files: [Int: Int64] = [:]
        for name in try Disk.list(folder) {
            guard let n = DataFile.number(name) else { continue }
            do { files[n] = try Disk.status(Disk.join(folder, name)).st_size } catch let error as BackupError where error.code == ENOENT {
                // Another computer that cleans up can have deleted it just now. If it is still listed, something is wrong.
                if try Disk.list(folder).contains(name) { throw error }
            }
        }
        return files
    }

    // MARK: Removing

    /// Makes this Mac forget the backup. What is on the share stays, and so does the key in the
    /// Keychain, so the backup can be used again.
    public func forget() throws {
        let local = try File(home.folder(config.name) + "/lock", O_RDWR | O_CREAT)
        guard flock(local.fd, LOCK_EX | LOCK_NB) == 0 else { throw BackupError("\"\(config.name)\" is being used right now") }
        catalog.db.close()
        do { try FileManager.default.removeItem(atPath: home.folder(config.name)) } catch {
            throw BackupError("Can't remove the settings: \(error.localizedDescription)")
        }
    }

    /// Deletes the backup itself, and then forgets it. Only touches files that TurnBackTime
    /// makes: if there is anything else in the folder, that and the folder stay.
    /// Returns the names of what was left.
    @discardableResult
    public func deleteEverything(alsoOfOthers: Bool = false) throws -> [String] {
        try openShare()
        try lock()
        defer { endWriting() }
        if !alsoOfOthers {
            // Only looks who else is there now. What waits here goes too. Nothing is loaded without need,
            // because after an interruption that may not be possible any more.
            if let base = try catalog.base() {
                if try !isNewest(base, dataFiles()) {
                    try moveWaitingAside()
                    try loadFromShare { _ in }
                }
            } else { try synchronize { _ in } }
            let others = try others()
            guard others.isEmpty else { throw BackupError("This backup also has the files of \(others.map(\.name).joined(separator: ", ")), which this Mac didn't know yet. Nothing was deleted. Make a backup with the drive connected first, and then delete this Mac's files again") }
        }
        let ours = [Self.catalogName, Self.settingsName, Self.lockName]
        func isOurs(_ name: String) -> Bool {
            if name.hasPrefix(Self.lockName + ".") { return true }
            var base = name
            for suffix in [".tmp", ".new"] where base.hasSuffix(suffix) { base.removeLast(suffix.count) }
            return DataFile.number(base) != nil || ours.contains(base) || (base == RepositoryInfo.fileName && base != name)
        }
        // The file that says what this is goes last, so that after an interruption it can be
        // deleted by trying again.
        for name in try Disk.list(directory) where isOurs(name) && name != Self.lockName {
            try confirmLock()
            do { try Disk.discard(Disk.join(directory, name)) } catch where name.hasPrefix(Self.lockName + ".") {
                // An old lock that is still open somewhere, see `discardLock`. It is empty.
            }
        }
        tookOver = false  // no file is left that somebody could go on in
        unlock()
        try Disk.discard(Disk.join(directory, RepositoryInfo.fileName))
        let left = try Disk.list(directory).filter { !$0.hasPrefix(Self.lockName + ".") }
        if left.isEmpty { rmdir(directory) }
        home.keys.delete(info.id.uuidString)
        if let share = config.share { home.dropNetworkPassword(for: share, usedBy: config.name) }
        try forget()
        return left
    }

    // MARK: Locking

    struct Lock: Codable {
        var machine: String
        var host: String
        var since: Date
        /// Different for every lock, so that a computer can tell that it lost its own.
        var token: String?
        /// Goes up while the computer is at work. Nil from older versions, which don't do that.
        var beat: Int?
        /// Its owner took over from somebody who may only be asleep, and still has to know that after a crash.
        var tookOver: Bool?
        /// Tells a Mac from one that was made from a copy of its disk, with the same `machine`. Nil from older versions.
        var hardware: String?

        /// Nobody has it, see `giveUpLock`.
        var isGivenUp: Bool { machine.isEmpty }
    }

    /// Another computer is writing to the backup now.
    public struct Busy: Error, CustomStringConvertible, LocalizedError {
        public var description: String
        public var errorDescription: String? { description }
    }

    /// Another process on this Mac is writing to the backup now.
    public struct BusyHere: Error, CustomStringConvertible, LocalizedError {
        public var description: String
        public var errorDescription: String? { description }
    }

    /// Nil when there is none.
    private static func lookAtLock(_ path: String) throws -> (data: Data, lock: Lock?)? {
        let file: File
        do { file = try File(path, O_RDONLY) } catch let error as BackupError where error.code == ENOENT { return nil }
        return try readLock(file)
    }

    private static func readLock(_ file: File) throws -> (data: Data, lock: Lock?) {
        _ = fcntl(file.fd, F_NOCACHE, 1)
        let data = try file.read(at: 0, count: 4096)
        return (data, try? JSON.decoder().decode(Lock.self, from: data))
    }

    private static func readLock(_ path: String) -> (data: Data, lock: Lock?)? { try? lookAtLock(path) }

    private static func write(_ lock: Lock, to file: File) throws {
        let data = try JSON.encoder().encode(lock)
        guard lseek(file.fd, 0, SEEK_SET) == 0 else { throw BackupError.posix("Can't write", file.path) }
        try file.write(data)
        guard ftruncate(file.fd, Int64(data.count)) == 0 else { throw BackupError.posix("Can't write", file.path) }
    }

    /// Takes a lock away. The computer that it is from can be asleep with the file open: until it
    /// wakes up, a network drive then doesn't delete it, and doesn't put another file in its place.
    /// So it gets a name that is used only once, and it is no problem when that one stays.
    private static func discardLock(_ path: String) throws {
        let aside = path + ".old-" + UUID().uuidString
        try Disk.move(path, to: aside)
        try? Disk.discard(aside)
    }

    /// Leaves the lock to whoever comes next, as one that isn't kept up any more. Somebody may be asleep
    /// in the middle of writing. Without a lock, the next one wouldn't know that, and write in the same file.
    private func giveUpLock(_ path: String, _ token: String? = nil) throws {
        do {
            let file = try File(path, O_RDWR)
            guard try token == nil || Self.readLock(file).lock?.token == token else { return }
            try Self.write(Lock(machine: "", host: home.computerName, since: Date(), token: UUID().uuidString, beat: 0), to: file)
            try file.sync()
            // Versions up to 0.1.41 only look at the date.
            let longAgo = timespec(tv_sec: 978_307_200, tv_nsec: 0)
            futimens(file.fd, [longAgo, longAgo])
        } catch {
            // It can be the lock of somebody who took over meanwhile.
            if let token, Self.readLock(path)?.lock?.token != token { return }
            // `lock` looks for this too, but older versions don't.
            try Disk.move(path, to: path + ".old-" + UUID().uuidString)
        }
    }

    /// The date that the drive gives a new file, because the clocks of two computers can differ. Nil when that doesn't work.
    func timeOnTheDrive() -> Date? {
        let probe = Disk.join(directory, Self.lockName + ".probe-" + UUID().uuidString)
        defer { unlink(probe) }
        guard let file = try? File(probe, O_WRONLY | O_CREAT | O_EXCL), (try? file.write(Data([10]))) != nil, (try? file.sync()) != nil,
            let now = try? Disk.status(probe) else { return nil }
        return Date(timeIntervalSince1970: Double(now.modified) / 1e9)
    }

    /// Whether a lock hasn't been touched for a long time. That can also be one with a date in the future, from when
    /// the clock of the drive was wrong.
    private func isAbandoned(_ path: String) -> Bool {
        guard let now = timeOnTheDrive(), let then = try? Disk.status(path) else { return false }
        return abs(now.timeIntervalSince1970 - Double(then.modified) / 1e9) >= lockExpires
    }

    /// Shows the others that we are still at work.
    private func keepLock(_ path: String, _ mine: Lock) {
        let timer = DispatchSource.makeTimerSource(queue: lockQueue)
        timer.schedule(deadline: .now() + lockBeat, repeating: lockBeat)
        var beat = 0
        let looked = lookedAtLock
        timer.setEventHandler {
            // Reads and writes the same file, whatever it is called by then: another computer can take over in
            // between. Not open all the time, because a network drive doesn't delete it then.
            guard let file = try? File(path, O_RDWR), (try? Self.readLock(file))?.lock?.token == mine.token else { return }  // lost; the next write finds out
            looked()
            beat += 1
            var new = mine
            new.beat = beat
            try? Self.write(new, to: file)
        }
        timer.resume()
        lockTimer = timer
    }

    /// Another computer went on while this one was asleep. A type of its own, because a
    /// `BackupError` without a code is taken for damaged data.
    struct LostLock: Error, CustomStringConvertible, LocalizedError {
        var description: String { "Another computer took over while this Mac was out of reach. The next backup goes on from there" }
        var errorDescription: String? { description }
    }

    /// If this Mac slept for long, another computer can have gone on. Then nothing that was
    /// written since the last commit counts, and what is on the share now can be the other
    /// one's. So this comes right before everything that writes to a data file or deletes one,
    /// and after a commit, before giving up what that replaces.
    func confirmLock() throws {
        guard !isOffline, !ignoresLostLock, let lockToken else { return }
        let path = Disk.join(directory, Self.lockName)
        // Not in the middle of a beat. A drive that is gone, or can't be read just now, says so
        // here, and isn't another computer.
        let there = try lockQueue.sync { try Self.lookAtLock(path) }
        if there?.lock?.token == lockToken { return lookedAtLock() }
        if there == nil { _ = try Disk.status(directory) }
        throw LostLock()
    }

    private func isLockLost() -> Bool {
        do { try confirmLock() } catch { return error is LostLock }
        return false
    }

    /// Only one backup or cleanup may write at a time, from any computer. A lock that isn't kept
    /// up any more is taken over, and then `tookOver` is set: its owner may only be asleep and go
    /// on later, so nothing may be written where it was writing.
    func lock() throws {
        try lockHere()
        (tookOver, hasSaved) = (false, false)
        if isOffline { return }
        let machine = try home.machineID()
        let mine = Lock(machine: machine, host: home.computerName, since: Date(), token: UUID().uuidString, beat: 0,
                        hardware: hardware.map { sha256(Data(($0 + machine).utf8)).hex })
        let share = Disk.join(directory, Self.lockName)
        for _ in 0..<4 {
            do {
                let file = try explainingRefusal(to: "write to") { try File(share, O_WRONLY | O_CREAT | O_EXCL) }
                do {
                    try Self.write(mine, to: file)
                    try file.sync()
                    keepLock(share, try afterTakingOver(mine, file))
                } catch {
                    // Nobody could tell whose it is, so it would keep everybody away.
                    guard let there = Self.readLock(share), there.lock == nil || there.lock?.token == mine.token,
                        (try? Self.discardLock(share)) != nil, isAway(error) else { throw error }
                    // The drive did delete it, so it isn't away. Network drives say that when they are full.
                    throw BackupError("Can't write to \(directory). Is the drive full?", code: ENOSPC)
                }
                lockToken = mine.token
                return lookedAtLock()
            } catch let error as BackupError where error.code == EEXIST {
                guard let (data, other) = try Self.lookAtLock(share) else { continue }  // gone just now
                // We hold the lock on this Mac, so a lock from this Mac is left over from a crash.
                let isOurs = other?.machine == mine.machine && (other?.hardware == nil || other?.hardware == mine.hardware)
                if isOurs, other?.tookOver == nil {
                    try explainingRefusal(to: "write to") { try Self.discardLock(share) }
                    continue
                }
                guard isOurs || other?.isGivenUp == true || ((other == nil || other?.beat != nil) && isAbandoned(share)) else {
                    let unlock = "turnback unlock --backup \"\(config.name)\""
                    guard let other else { throw Busy(description: "Another computer is using the backup, or stopped just when it began. That ends by itself after 15 minutes, or at once with: \(unlock)") }
                    let who = "\(other.host) is using the backup since \(other.since.formatted())"
                    throw Busy(description: other.beat == nil ? "\(who). If that isn't true, run: \(unlock)" : "\(who). Only one can write at a time")
                }
                let aside = share + ".old-" + UUID().uuidString
                guard rename(share, aside) == 0 else {
                    if errno == ENOENT { continue }
                    throw BackupError.posix("Can't replace", share)
                }
                if Self.readLock(aside)?.data == data { tookOver = true } else { renamex_np(aside, share, UInt32(RENAME_EXCL)) }  // somebody else was first
            }
        }
        throw BackupError("Can't lock the backup")
    }

    /// Finds out whether this lock replaces one that was taken over, and writes that in it. The old one is
    /// still there then, under another name. Whoever moved it isn't always the one who gets the new lock.
    private func afterTakingOver(_ mine: Lock, _ file: File) throws -> Lock {
        var mine = mine
        let names = try Disk.list(directory)
        // Left behind by a computer that stopped just when it looked at the time.
        for name in names where name.hasPrefix(Self.lockName + ".probe-") { try? Disk.remove(Disk.join(directory, name)) }
        let old = names.filter { $0.hasPrefix(Self.lockName + ".old-") }.map { Disk.join(directory, $0) }
        // Not our own, which somebody took for the old one, and puts back.
        let replaced = old.filter { !$0.hasSuffix(".tmp") && Self.readLock($0)?.lock?.token != mine.token }
        if tookOver || !replaced.isEmpty {
            (tookOver, mine.tookOver) = (true, true)
            try Self.write(mine, to: file)
            try file.sync()
        }
        // Not being able to delete them is no problem, see `discardLock`. Later it can be.
        for path in replaced { try? Disk.discard(path) }
        for path in old where path.hasSuffix(".tmp") { try? Disk.remove(path) }
        return mine
    }

    private var readingPath: String { home.folder(config.name) + "/reading" }

    /// As long as somebody has this, no cleanup starts on this Mac. A restore or a check reads for
    /// a long time without the lock, and a cleanup on a schedule would delete what it still needs.
    /// Not having it is no reason to fail.
    func keepFromCleanup() -> AnyObject? {
        guard let file = try? File(readingPath, O_RDWR | O_CREAT) else { return nil }
        // At most this waits for somebody who only looks.
        return flock(file.fd, LOCK_SH) == 0 ? file : nil
    }

    /// Only looks: what starts to read during a cleanup finds everything in its new place.
    func isBeingRead() -> Bool {
        guard let file = try? File(readingPath, O_RDWR | O_CREAT) else { return false }
        return flock(file.fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    /// Keeps other processes on this Mac away.
    private func lockHere() throws {
        if localLock != nil { return }
        let path = home.folder(config.name) + "/lock"
        let local = try File(path, O_RDWR | O_CREAT)
        guard flock(local.fd, LOCK_EX | LOCK_NB) == 0 else { throw BusyHere(description: "\"\(config.name)\" is already being used by another TurnBackTime process") }
        localLock = local
        try? putBack()
    }

    /// Does what a merge that crashed couldn't do any more. One that is still at work has the lock.
    func putBackAfterCrash() {
        if localLock == nil, isMoved, (try? lockHere()) != nil { unlock() }
    }

    func unlock() {
        lockTimer?.cancel()
        lockTimer = nil
        lockQueue.sync {}  // not in the middle of a beat
        let share = Disk.join(directory, Self.lockName)
        if let lockToken {
            if tookOver && !hasSaved { try? giveUpLock(share, lockToken) }
            else if Self.readLock(share)?.lock?.token == lockToken { try? Self.discardLock(share) }
        }
        lockToken = nil
        localLock = nil
    }

    public func forceUnlock() throws {
        try openShare()
        let path = Disk.join(directory, Self.lockName)
        do { try giveUpLock(path) } catch where !Disk.exists(path) {}  // nobody has it, or not any more
    }

    // MARK: Starting and ending a write

    /// Locks, copies what was waiting on this Mac, brings the catalog in line with the share,
    /// and gets ready to append. With `offline`, a drive that isn't there is no problem: what
    /// is new is then kept on this Mac. `away` is why the drive isn't there, if that is known.
    func beginWriting(offline: Bool = false, away: Error? = nil, log: (String) -> Void, cancelled: () -> Bool = { false },
                      copied: (Int64, Int64) -> Void = { _, _ in }) throws {
        do {
            if let away { throw away }
            try openShare()
            openedShare()
            // For a while, macOS still knows what it read from a drive that is gone, so that may only come out here.
            try lock()
        } catch {
            guard offline, !(error is Busy), !(error is BusyHere), away != nil || isAway(error), try canWorkOffline() else { throw error }
            localLock = nil
            try openOffline()
            log("\(error)")
            try lock()
        }
        if isOffline {
            try prepareWaiting()
        } else {
            try copyWaiting(log: log, cancelled: cancelled, progress: copied)
            try synchronize(log: log)
        }
        let folder = isOffline ? waitingFolder : directory
        let head = try catalog.head()
        // Data files past the last commit hold only unfinished work. Unless its owner can still
        // come back: then we stay away from its files, and begin a new one.
        let files = try dataFiles(in: folder)
        for number in files.keys where number > head.end.file && !tookOver {
            try confirmLock()
            try Disk.discard(Disk.join(folder, DataFile.name(number)))
        }
        try confirmLock()
        let writer = try DataWriter(directory: folder, repository: info.id, maxFileSize: maxFileSize, resumeAt: head.end,
                                    startingAfter: tookOver ? files.keys.max() : nil)
        writer.failAfterBytes = failAfterBytes
        writer.mayWrite = { [unowned self] in try confirmLock() }
        self.writer = writer
        try catalog.db.script("BEGIN IMMEDIATE")
        // Becomes permanent with the first commit, and not without one.
        if isOffline, try catalog.base() == nil { try catalog.setBase(head) }
        catalog.journal = { [unowned self] in try self.addToList($0) }
        me = try takePlace()
        if isOffline { return }
        // After a salvage, don't leave the backup depending on the damaged lists.
        if try catalog.meta("needs_full_list") != nil {
            try catalog.db.run("DELETE FROM meta WHERE key='needs_full_list'")
            try commit(run: nil, full: true)
        }
        if isMoved { try mergeMoved(cancelled: cancelled) }
    }

    /// Undoes everything since the last commit and releases the locks.
    func endWriting() {
        let started = writer?.started ?? []
        stopWriting()
        // The next one leaves every file alone that is there, so nobody else would delete these.
        if tookOver && !hasSaved {
            for number in started where (try? confirmLock()) != nil { try? Disk.discard(Disk.join(directory, DataFile.name(number))) }
        }
        if localLock != nil { try? putBack() }
        unlock()
    }

    private func stopWriting() {
        catalog.journal = nil
        if writer != nil {
            func last() -> Int64 { (try? catalog.db.number("SELECT max(id) FROM versions")) ?? 0 }
            let used = last()
            try? catalog.db.script("ROLLBACK")
            // The last commit can have arrived on the share all the same, with these numbers.
            if used > last() { try? catalog.setMeta("share_version", max(used, catalog.meta("share_version") ?? 0)) }
        }
        writer = nil
        listBuffer.removeAll()
        lists.removeAll()
    }

    /// Call after the last commit, while still holding the lock. Everything is on the share by then, also
    /// what is in the copy of the catalog. So when that can't be written, it is only a warning.
    func finishWriting(forceCatalogCopy: Bool = false) {
        stopWriting()
        if !isOffline {
            do { try copyCatalogToShare(force: forceCatalogCopy) } catch where !isLockLost() {
                warnings.append(Self.notCopied + "\(error)")
            } catch {}  // another computer went on, and looks after it
        }
        unlock()
    }

    static let notCopied = "The backup is complete, but the copy of the catalog on the drive couldn't be written: "

    private func addToList(_ entry: Entry) throws {
        listBuffer.append(try encoder.encode(entry))
        listBuffer.append(10)
        if listBuffer.count >= 4 << 20 { try flushList() }
    }

    private func flushList() throws {
        guard !listBuffer.isEmpty else { return }
        lists.append((try append(.list, listBuffer), cipher.hash(listBuffer).hex))
        listBuffer.removeAll(keepingCapacity: true)
    }

    @discardableResult
    private func append(_ type: RecordType, _ content: Data) throws -> Location {
        let (header, payload) = try cipher.pack(type, content, hash: cipher.hash(content))
        return try writer!.append(header, payload)
    }

    /// Makes everything so far permanent: first on the share, then on this Mac. If we stop
    /// between the two, `synchronize` catches up from the share.
    /// Returns the first data file that this commit's lists are in.
    @discardableResult
    func commit(run: RunInfo?, full: Bool = false) throws -> Int {
        guard let writer else { throw BackupError("Not writing") }
        if full {
            // A full list replaces all earlier ones.
            listBuffer.removeAll()
            lists.removeAll()
            try catalog.forEachEntry(addToList)
        }
        try flushList()
        let head = try catalog.head()
        let commit = Commit(sequence: head.sequence + 1, time: Date(), full: full,
                            previous: head.sequence == 0 || full ? nil : head.commit, lists: lists.map(\.place), run: run,
                            previousHash: head.sequence == 0 || full ? nil : try catalog.headHash(), listHashes: lists.map(\.hash))
        try confirmLock()
        let content = try encoder.encode(commit), location = try append(.commit, content)
        try writer.appendTrailer(sequence: commit.sequence, commit: location)
        // If another computer took over just before that, its backup is the one that counts. Then
        // nothing may be given up that this commit was meant to replace.
        try confirmLock()
        hasSaved = true
        let firstFile = lists.first?.place.file ?? location.file
        lists.removeAll()

        if failBeforeLocalCommit { throw BackupError("Simulated crash") }
        try catalog.setHead(.init(sequence: commit.sequence, commit: location, end: writer.position), hash: cipher.hash(content).hex)
        try catalog.db.script("COMMIT; BEGIN IMMEDIATE")
        home.setLastPlace(me.id, config.name)
        home.setClaim(nil, config.name)
        return firstFile
    }

    // MARK: Matching the catalog to the share

    /// Reads every list still in use. Used by verify.
    func checkLists(_ reader: DataReader) throws -> Int {
        var count = 0
        let head = try catalog.head()
        var next: Location? = head.sequence > 0 ? head.commit : nil, hash = try catalog.headHash()
        while let location = next {
            let c = try readCommit(reader, location, hash)
            for i in c.lists.indices { _ = try readList(reader, c, i); count += 1 }
            (next, hash) = c.full ? (nil, nil) : (c.previous, c.previousHash)
        }
        return count
    }

    /// `hash` is what the next commit says that is there.
    func readCommit(_ reader: DataReader, _ location: Location, _ hash: String? = nil) throws -> Commit {
        let record = try reader.record(at: location, expecting: .commit)
        if let hash, record.header.hash.hex != hash { throw Self.replaced(location) }
        return try JSON.decoder().decode(Commit.self, from: record.content)
    }

    private func readList(_ reader: DataReader, _ c: Commit, _ i: Int) throws -> Data {
        let record = try reader.record(at: c.lists[i], expecting: .list)
        if let hashes = c.listHashes, i >= hashes.count || record.header.hash.hex != hashes[i] { throw Self.replaced(c.lists[i]) }
        return record.content
    }

    private static func replaced(_ l: Location) -> BackupError { BackupError("Another list than expected in \(DataFile.name(l.file)) at \(l.offset)") }

    /// Finds the newest complete commit on the share.
    func newestCommit(_ reader: DataReader, files: [Int: Int64], after known: Catalog.Head) throws -> (Trailer, Int)? {
        for number in files.keys.sorted(by: >) where number >= known.end.file {
            if let t = try reader.lastTrailer(file: number, repository: info.id,
                                              floor: number == known.end.file ? known.end.offset : 0) {
                return (t, number)
            }
        }
        return nil
    }

    /// Whether the share has this commit, in the same place. Asks the open file how large it is: of one that
    /// isn't open, macOS tells for some seconds what it knew before another computer wrote to it.
    func hasCommit(_ head: Catalog.Head, _ reader: DataReader, _ files: [Int: Int64]) throws -> Bool {
        let at = head.end.offset - Int64(Trailer.size)
        guard files[head.end.file] != nil, try reader.size(of: head.end.file) >= head.end.offset else { return false }
        let bytes = try reader.bytes(at: Location(file: head.end.file, offset: at), count: Trailer.size)
        return Trailer(bytes, repository: info.id, at: at)?.sequence == head.sequence
    }

    var mismatch: BackupError {
        BackupError("The backup on the share doesn't match this Mac's catalog. To load the catalog from the share, run: turnback rebuild --backup \"\(config.name)\"")
    }

    /// The share went on, but not from where this Mac is: another computer cleaned up, or took
    /// over while this Mac was asleep.
    private struct WentElsewhere: Error {}

    func synchronize(log: (String) -> Void) throws {
        // Another process on this Mac can have kept something here just now. Loading the catalog would lose that.
        guard try catalog.base() == nil else { return }
        do { try catchUp(log: log) } catch is WentElsewhere {
            // Without `salvaging`: what is written next would leave out for good, and for every
            // computer, what couldn't be read just now.
            log("The backup was reorganised. Loading the catalog again")
            try loadFromShare(log: log)
        }
    }

    /// Before the files of another computer are shown: hears from the share what is new, also about computers
    /// that joined since. When that isn't possible it says why, and what this Mac knows can be old.
    /// Returns whether there was anything new.
    @discardableResult
    public func lookForNew(log: (String) -> Void = { _ in }) throws -> Bool {
        guard try catalog.base() == nil else { throw BackupError("New versions wait on this Mac, and a backup has to copy them to the drive first") }
        do { try openShare() } catch where isAway(error) { throw BackupError("The backup drive isn't connected") }
        for _ in 0..<10 {
            do { return try follow(log: log) } catch is BusyHere { Thread.sleep(forTimeInterval: busyWait) }
        }
        throw BackupError("“\(config.name)” is being used by another TurnBackTime process")
    }

    /// Before reading without the lock: another computer can have cleaned up since our last backup, and
    /// then much is in another place than this Mac's catalog says. Returns whether there was anything new.
    func followTheShare() throws -> Bool {
        let before = try catalog.head()
        for _ in 0..<600 {
            do { return try follow { _ in } } catch is BusyHere {
                // Somebody else on this Mac is writing. That begins with this, but it can take a while.
                let head = try catalog.head()
                guard try head.sequence > 0 && hasMoved(since: head) else { break }
                Thread.sleep(forTimeInterval: busyWait)
            }
        }
        return try catalog.head() != before
    }

    /// This only reads the share, so other computers can go on.
    private func follow(log: (String) -> Void) throws -> Bool {
        // What waits here first has to be copied, and that is for the next backup.
        guard !isOffline, try catalog.base() == nil else { return false }
        let before = try catalog.head()
        if try before.sequence > 0 && isNewest(before, dataFiles()) { return false }
        try lockHere()
        defer { unlock() }
        try synchronize(log: log)
        return try catalog.head() != before
    }

    /// Something waits on this Mac, and meanwhile another computer cleaned up or took over. Then what
    /// was on the share can be in another place, and only a backup finds out where. A type of its
    /// own, because nothing is damaged.
    struct BehindTheShare: Error, CustomStringConvertible, LocalizedError {
        var description: String { "Another computer reorganised the backup while new versions wait on this Mac. Make a backup first, which brings this Mac up to date" }
        var errorDescription: String? { description }
    }

    /// `isMissing` says that a data file couldn't be found. It can have had only lists, which the catalog doesn't say.
    func isBehind(isMissing: Bool = false) throws -> Bool {
        guard !isOffline, let base = try catalog.base() else { return false }
        if isMissing, let (newest, _) = try newestCommit(reader, files: dataFiles(), after: base), newest.sequence > base.sequence { return true }
        return try hasMoved(since: base)
    }

    /// Whether the share no longer has this commit, or a data file that was there by then.
    func hasMoved(since head: Catalog.Head) throws -> Bool {
        let files = try dataFiles()
        return try !hasCommit(head, reader, files)
            || catalog.db.query("SELECT DISTINCT file FROM objects WHERE file<=?", [.int(Int64(head.end.file))]) { Int($0.int(0)) }.contains { files[$0] == nil }
    }

    /// Whether the share has nothing after this commit, and still has it.
    private func isNewest(_ head: Catalog.Head, _ files: [Int: Int64]) throws -> Bool {
        let reader = self.reader
        return try files.keys.max() == head.end.file && hasCommit(head, reader, files) && reader.size(of: head.end.file) == head.end.offset
    }

    private func catchUp(log: (String) -> Void) throws {
        let head = try catalog.head()
        let files = try dataFiles()
        let reader = self.reader
        if try head.sequence > 0 && isNewest(head, files) { return }
        let isKnown = try head.sequence == 0 || hasCommit(head, reader, files)
        let newest = try newestCommit(reader, files: files, after: head)
        guard isKnown else {
            // Never go back to something older by ourselves.
            guard let (trailer, file) = newest, trailer.sequence > head.sequence else { throw mismatch }
            try check(trailer, in: file, reader)
            throw WentElsewhere()
        }
        guard let (trailer, file) = newest else { return }
        log("Catching up with the share")
        do { try replay(reader, to: trailer, in: file, from: head) } catch {
            if error is WentElsewhere { throw error }
            throw unreadable(error)
        }
    }

    /// A trailer can be made without the key, so its commit has to say the same.
    func check(_ trailer: Trailer, in file: Int, _ reader: DataReader) throws {
        do {
            guard try readCommit(reader, Location(file: file, offset: trailer.commitOffset)).sequence == trailer.sequence else { throw mismatch }
        } catch { throw unreadable(error) }
    }

    /// Going on without what can't be read is for the user to decide, except when the drive was the problem.
    private func unreadable(_ error: Error) -> Error {
        if error is ListsUnreadable { return error }
        if let error = error as? BackupError, error.code != nil || error.message.contains("turnback rebuild") { return error }
        return ListsUnreadable(reason: "\(error)", backup: config.name, isShared: info.format > 1)
    }

    /// Applies every commit after `head`, or everything since the last full list.
    private func replay(_ reader: DataReader, to trailer: Trailer, in file: Int, from head: Catalog.Head) throws {
        let newest = Location(file: file, offset: trailer.commitOffset)
        let record = try reader.record(at: newest, expecting: .commit), hash = record.header.hash.hex
        guard try JSON.decoder().decode(Commit.self, from: record.content).sequence == trailer.sequence else { throw BackupError("The newest list on the share is damaged") }
        var commits: [(Commit, Location)] = []
        var next: Location? = newest, expected: String? = hash
        while let location = next {
            let c = try readCommit(reader, location, expected)
            if c.sequence <= head.sequence { break }
            commits.append((c, location))
            (next, expected) = c.full ? (nil, nil) : (c.previous, c.previousHash)
        }
        guard let oldest = commits.last?.0, oldest.full || oldest.sequence == head.sequence + 1 else {
            if head.sequence > 0 { throw WentElsewhere() }
            throw BackupError("A list on the share is missing")
        }
        if !oldest.full, head.sequence > 0 {
            if oldest.previous != head.commit { throw WentElsewhere() }
            // The same place, but not what this Mac has: another computer took over and wrote its own there.
            if let theirs = oldest.previousHash, let ours = try catalog.headHash(), theirs != ours { throw WentElsewhere() }
        }
        try transaction {
            if oldest.full || head.sequence == 0 { try catalog.clear() }
            for (c, _) in commits.reversed() { try apply(c, reader) }
            try catalog.setHead(.init(sequence: trailer.sequence, commit: newest,
                                      end: Location(file: file, offset: trailer.ownOffset + Int64(Trailer.size))), hash: hash)
        }
    }

    private func apply(_ c: Commit, _ reader: DataReader) throws {
        let decoder = JSON.decoder()
        for i in c.lists.indices {
            for line in try readList(reader, c, i).split(separator: 10) {
                try catalog.apply(decoder.decode(Entry.self, from: Data(line)))
            }
        }
        if let run = c.run { try catalog.put(run) }
    }

    func transaction(_ body: () throws -> Void) throws {
        try catalog.db.script("BEGIN IMMEDIATE")
        do {
            try body()
            try catalog.db.script("COMMIT")
        } catch {
            try? catalog.db.script("ROLLBACK")
            throw error
        }
    }

    /// Replaces this Mac's catalog with what the share says. What still waits on this Mac is
    /// added to that.
    public func rebuild(salvaging: Bool = true, log: (String) -> Void = { _ in }) throws {
        try openShare()
        try lockHere()  // only reads the share, so others can go on
        defer { endWriting() }
        if try catalog.base() != nil { try moveWaitingAside() }
        try loadFromShare(salvaging: salvaging, log: log)
        guard isMoved else { return }
        try beginWriting(log: log)
        finishWriting()
    }

    /// With `salvaging`, lists that are damaged are left out. Otherwise what this Mac knows stays as it is then.
    /// This only reads the share: what waits here can be in the same places.
    func loadFromShare(salvaging: Bool = false, log: (String) -> Void) throws {
        let reader = DataReader(directory: directory, cipher: cipher)
        let files = try dataFiles()

        // Quick way: the daily copy, plus the lists written since.
        let copy = Disk.join(directory, Self.catalogName)
        if Disk.exists(copy) {
            do {
                log("Loading the catalog from the share")
                try loadCopy(copy)
                try catchUp(log: log)
                return
            } catch {
                log("The catalog on the share can't be used (\(error)). Rebuilding from the data files")
            }
        }
        guard let (trailer, file) = try newestCommit(reader, files: files, after: .empty) else {
            if files.isEmpty { return try transaction { try catalog.clear() } }
            throw BackupError("No finished backup was found on the share")
        }
        do {
            try replay(reader, to: trailer, in: file, from: .empty)
        } catch {
            if !salvaging || (error as? BackupError)?.code != nil { throw unreadable(error) }
            log("The lists are damaged (\(error)). Searching all data files, which can take a while")
            try salvage(reader, files: files, newest: trailer, in: file)
        }
    }

    private func loadCopy(_ copy: String) throws {
        let temp = home.folder(config.name) + "/catalog.incoming"
        let packed = temp + ".zst"
        defer { for suffix in ["", "-wal", "-shm", ".zst"] { unlink(temp + suffix) } }
        if cipher.isOn {
            try cipher.decryptFile(from: copy, to: packed, use: "catalog")
            try Zstd.decompressFile(from: packed, to: temp)
        } else {
            try Zstd.decompressFile(from: copy, to: temp)
        }
        do {
            let incoming = try Catalog(path: temp).db  // also brings an older one up to date
            guard try incoming.query("PRAGMA integrity_check", [], { $0.text(0) }) == ["ok"],
                try incoming.number("SELECT count(*) FROM sqlite_master WHERE type NOT IN ('table', 'index') OR ifnull(rootpage, 0) <= 0") == 0,
                try incoming.number("SELECT count(*) FROM nodes WHERE name IN ('', '.', '..') OR instr(name, '/') > 0 OR instr(name, char(0)) > 0 OR parent >= id") == 0 else { throw BackupError("it is damaged") }
        }
        try replaceCatalog(with: temp)
    }

    func replaceCatalog(with path: String, _ then: () throws -> Void = {}) throws {
        try catalog.db.run("ATTACH DATABASE ? AS incoming", [.text(path)])
        defer { try? catalog.db.script("DETACH DATABASE incoming") }
        try transaction {
            try catalog.clear()
            for table in ["meta", "computers", "runs", "nodes", "versions", "chunks", "objects"] {
                try catalog.db.script("INSERT INTO main.\(table) SELECT * FROM incoming.\(table)")
            }
            try then()
        }
    }

    /// Last resort, when a commit in the middle is damaged: read every record header in every
    /// data file and use each commit that is still readable.
    private func salvage(_ reader: DataReader, files: [Int: Int64], newest: Trailer, in file: Int) throws {
        /// Nil when it is damaged. A drive that doesn't answer is no reason to leave anything out.
        func readable<T>(_ read: (DataReader) throws -> T) throws -> T? {
            do { return try read(reader) } catch {
                if (error as? BackupError)?.code != nil { throw error }
                return try? read(DataReader(directory: directory, cipher: cipher))  // a new one, in case something went wrong on the way
            }
        }
        var found: [Int64: Commit] = [:]
        for (number, size) in files.sorted(by: { $0.key < $1.key }) {
            var offset = DataFile.headerSize
            while offset + Int64(RecordHeader.size) <= size {
                let here = Location(file: number, offset: offset)
                if let h = RecordHeader(try reader.bytes(at: here, count: RecordHeader.size)) {
                    if h.type == .commit, let c = try readable({ try readCommit($0, here) }) { found[c.sequence] = c }
                    offset += Int64(RecordHeader.size) + h.storedLength
                    continue
                }
                // Not a record: a trailer, or damage. Look for the next record.
                let count = Int(min(size - offset, 8 << 20))
                let block = try reader.bytes(at: here, count: count)
                if let hit = block.range(of: RecordHeader.magic, in: 1..<block.count) {
                    offset += Int64(hit.lowerBound)
                } else {
                    offset += Int64(max(1, count - 3))
                }
            }
        }
        let start = found.values.filter(\.full).map(\.sequence).max() ?? 0
        let usable = found.values.filter { $0.sequence >= start }.sorted { $0.sequence < $1.sequence }
        guard !usable.isEmpty else { throw BackupError("No readable lists were found on the share") }
        // A commit that is damaged itself also had at least one.
        var lists = max(0, Int(newest.sequence - max(start, 1)) + 1 - usable.count), versions: Int64 = 0
        try transaction {
            try catalog.clear()
            for c in usable {
                for i in c.lists.indices {
                    guard let content = try readable({ try readList($0, c, i) }) else { lists += 1; continue }
                    for line in content.split(separator: 10) {
                        let entry = try JSON.decoder().decode(Entry.self, from: Data(line))
                        // That the one before it ended can have been in a lost list. It would be replaced.
                        if let v = entry.version, v.endedRun == nil {
                            try catalog.db.run("UPDATE versions SET ended_run=? WHERE node=? AND ended_run IS NULL AND id<>?", [.int(v.createdRun), .int(v.node), .int(v.id)])
                        }
                        try catalog.apply(entry)
                    }
                }
                if let run = c.run { try catalog.put(run) }
            }
            // Versions whose data or folder was described in a lost list can't be used.
            try catalog.db.run("""
                DELETE FROM nodes WHERE id NOT IN (
                    WITH RECURSIVE tree(id) AS (
                        SELECT id FROM nodes WHERE parent IN (0, \(Catalog.aboveRoots)) UNION ALL SELECT n.id FROM nodes n JOIN tree t ON n.parent=t.id)
                    SELECT id FROM tree)
                """)
            try catalog.db.run("DELETE FROM versions WHERE node NOT IN (SELECT id FROM nodes)")
            versions += catalog.db.changes
            try catalog.db.run("DELETE FROM versions WHERE id IN (SELECT c.version FROM chunks c LEFT JOIN objects o ON o.id=c.object WHERE o.id IS NULL)")
            versions += catalog.db.changes
            try catalog.db.run("DELETE FROM chunks WHERE version NOT IN (SELECT id FROM versions)")
            try catalog.db.run("UPDATE versions SET metadata=NULL WHERE metadata NOT IN (SELECT id FROM objects)")
            try catalog.setHead(.init(sequence: newest.sequence,
                                      commit: Location(file: file, offset: newest.commitOffset),
                                      end: Location(file: file, offset: newest.ownOffset + Int64(Trailer.size))))
            try catalog.setMeta("needs_full_list", 1)
        }
        if lists > 0 { warnings.append("\(lists.formatted()) \(lists == 1 ? "list" : "lists") of the backup couldn't be read, so the versions in \(lists == 1 ? "it" : "them") are left out"
            + (versions > 0 ? ", and \(versions.formatted()) \(versions == 1 ? "other that needs" : "others that need") something in \(lists == 1 ? "it" : "them")" : "")) }
    }

    /// Puts a compressed copy of the catalog, and the settings, on the share.
    func copyCatalogToShare(force: Bool) throws {
        try confirmLock()
        let settings = try JSON.encoder(pretty: true).encode(config)
        let settingsPath = Disk.join(directory, Self.settingsName)
        let there = FileManager.default.contents(atPath: settingsPath).flatMap { try? cipher.openSettings($0) }
        // The settings of every computer are in the lists. This file is for finding out what the
        // backup is, and one computer looks after it.
        if there != settings, try currentPlace()?.id == catalog.computers().first?.id { try Disk.writeAtomically(cipher.sealSettings(settings), to: settingsPath) }
        let target = Disk.join(directory, Self.catalogName)
        if !force, let s = try? Disk.status(target),
            Date().timeIntervalSince1970 - Double(s.modified) / 1e9 < catalogCopyInterval { return }
        let temp = home.folder(config.name) + "/catalog.outgoing"
        let packed = temp + ".zst", fresh = target + ".new"
        unlink(temp)
        defer { unlink(temp); unlink(packed) }
        try catalog.db.run("VACUUM INTO ?", [.text(temp)])
        try Zstd.compressFile(from: temp, to: packed)
        try confirmLock()
        do {
            if cipher.isOn {
                try cipher.encryptFile(from: packed, to: fresh, use: "catalog")
            } else {
                let output = try File(fresh, O_WRONLY | O_CREAT | O_TRUNC), input = try File(packed, O_RDONLY)
                while case let block = try input.readUpTo(8 << 20), !block.isEmpty { try output.write(block) }
                try output.sync()
            }
            try confirmLock()
        } catch {
            // Half of it would only take space. When another computer went on, it can be that one's.
            if !isLockLost() { unlink(fresh) }
            throw error
        }
        // Emptied first, so recycle bins don't collect a copy every day. If we stop right here,
        // the catalog can still be rebuilt from the lists.
        if Disk.exists(target) { try Disk.discard(target) }
        try Disk.move(fresh, to: target)
        Disk.syncDirectory(directory)
    }
}
