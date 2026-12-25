import Foundation

public struct BackupConfig: Codable, Equatable {
    public var name: String
    /// The `.turnbacktime` folder, usually on a mounted network share.
    public var destination: String
    /// How to connect to the network drive when it isn't there. Nil when that is left to the user.
    public var share: NetworkShare?
    public var sources: [String]
    /// Files and folders inside the sources that are left out, as full paths.
    public var excludedPaths: [String]
    /// Patterns with .gitignore rules, relative to each source.
    public var exclude: [String]
    /// Skip node_modules, build output and the like, when the project file next to them shows
    /// that they can be recreated.
    public var skipRegenerable: Bool
    /// Leave out folders that the .gitignore files of git repositories in the sources name.
    public var useGitignore: Bool
    /// Back up what symbolic links point to as well. The link stays a link, and what it points
    /// to is backed up in its own place, so a restore puts everything back as it was.
    public var followLinks: Bool
    /// Nil when it only runs by hand.
    public var schedule: Schedule?
    /// When the drive isn't there, back up to this Mac and copy that to the drive later.
    public var offline: Bool
    /// The most that may wait on this Mac, in GB.
    public var offlineLimit: Int
    /// Old versions of a file are kept if they are among the newest `keepVersions`,
    /// or were replaced less than `keepDays` days ago.
    public var keepVersions: Int
    public var keepDays: Int
    /// How long deleted files are kept. 0 means forever.
    public var keepDeletedDays: Int
    /// When old versions that no longer need to be kept are deleted. Nil when that only happens by hand.
    public var cleanupSchedule: Schedule?
    /// After how many days without a complete backup the user hears about it. 0 is never.
    public var remindDays: Int
    /// Whether to say so when another computer in this backup hasn't made one for a week.
    public var watchOthers: Bool

    public static let defaultExcludes = [".DS_Store", ".Trash/", ".Spotlight-V100/", ".fseventsd/", ".TemporaryItems/"]

    public init(name: String, destination: String, sources: [String], excludedPaths: [String] = [], share: NetworkShare? = nil, exclude: [String] = defaultExcludes,
                skipRegenerable: Bool = true, useGitignore: Bool = false, followLinks: Bool = false, schedule: Schedule? = nil, offline: Bool = true, offlineLimit: Int = 10, keepVersions: Int = 10, keepDays: Int = 30, keepDeletedDays: Int = 180,
                cleanupSchedule: Schedule? = nil, remindDays: Int = 3, watchOthers: Bool = true) {
        self.name = name
        self.destination = destination
        self.sources = sources
        self.excludedPaths = excludedPaths
        self.share = share
        self.exclude = exclude
        self.skipRegenerable = skipRegenerable
        self.useGitignore = useGitignore
        self.followLinks = followLinks
        self.schedule = schedule
        self.offline = offline
        self.offlineLimit = offlineLimit
        self.keepVersions = keepVersions
        self.keepDays = keepDays
        self.keepDeletedDays = keepDeletedDays
        self.cleanupSchedule = cleanupSchedule
        self.remindDays = remindDays
        self.watchOthers = watchOthers
    }

    public func validate() throws {
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix(".") else { throw BackupError("\"\(name)\" can't be used as a backup name") }
        guard !sources.isEmpty else { throw BackupError("Choose at least one folder to back up") }
        guard keepVersions >= 1, keepDays >= 0, keepDeletedDays >= 0 else { throw BackupError("The settings for versions to keep aren't valid") }
        guard remindDays >= 0 else { throw BackupError("The days until a reminder aren't valid") }
        guard offlineLimit >= 1 else { throw BackupError("The limit for what waits on this Mac isn't valid") }
        try schedule?.validate()
        try cleanupSchedule?.validate()
        for a in sources {
            guard a.hasPrefix("/") else { throw BackupError("Source \(a) must be a full path") }
            for b in sources where a != b && (a.hasPrefix(b + "/") || b == "/") {
                throw BackupError("Source \(a) is already included in \(b)")
            }
        }
        guard Set(sources).count == sources.count else { throw BackupError("The same source is listed twice") }
    }
}

extension BackupConfig {
    /// Settings that were added later may be missing in a file.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(name: try c.decode(String.self, forKey: .name),
                  destination: try c.decode(String.self, forKey: .destination),
                  sources: try c.decode([String].self, forKey: .sources),
                  excludedPaths: try c.decode([String].self, forKey: .excludedPaths),
                  share: try c.decodeIfPresent(NetworkShare.self, forKey: .share),
                  exclude: try c.decode([String].self, forKey: .exclude),
                  skipRegenerable: try c.decode(Bool.self, forKey: .skipRegenerable),
                  useGitignore: try c.decodeIfPresent(Bool.self, forKey: .useGitignore) ?? false,
                  followLinks: try c.decodeIfPresent(Bool.self, forKey: .followLinks) ?? false,
                  schedule: try c.decodeIfPresent(Schedule.self, forKey: .schedule),
                  offline: try c.decodeIfPresent(Bool.self, forKey: .offline) ?? true,
                  offlineLimit: try c.decodeIfPresent(Int.self, forKey: .offlineLimit) ?? 10,
                  keepVersions: try c.decode(Int.self, forKey: .keepVersions),
                  keepDays: try c.decode(Int.self, forKey: .keepDays),
                  keepDeletedDays: try c.decode(Int.self, forKey: .keepDeletedDays),
                  cleanupSchedule: try c.decodeIfPresent(Schedule.self, forKey: .cleanupSchedule),
                  remindDays: try c.decodeIfPresent(Int.self, forKey: .remindDays) ?? 3,
                  watchOthers: try c.decodeIfPresent(Bool.self, forKey: .watchOthers) ?? true)
    }
}

/// Where this Mac keeps its settings and catalogs.
public struct Home {
    public let path: String
    let keys: KeyStore

    /// False for the settings of a test.
    public let isStandard: Bool

    public init(path: String? = nil) {
        if let other = path ?? ProcessInfo.processInfo.environment["TURNBACK_HOME"] {
            self.path = other
            isStandard = false
            keys = FileKeyStore(folder: other + "/keys")
        } else {
            self.path = NSHomeDirectory() + "/Library/Application Support/TurnBackTime"
            isStandard = true
            keys = KeychainStore()
        }
    }

    func folder(_ name: String) -> String { Disk.join(path, name) }
    public func configPath(_ name: String) -> String { folder(name) + "/config.json" }
    func catalogPath(_ name: String) -> String { folder(name) + "/catalog.sqlite" }

    public func names() -> [String] {
        ((try? Disk.list(path)) ?? []).filter { Disk.exists(configPath($0)) }
    }

    public func load(_ name: String) throws -> BackupConfig {
        guard let data = FileManager.default.contents(atPath: configPath(name)) else {
            throw BackupError(Disk.exists(configPath(name)) ? "Can't read \(configPath(name))" : "There is no backup called \"\(name)\"")
        }
        do {
            let config = try JSON.decoder().decode(BackupConfig.self, from: data)
            try config.validate()
            // Everything else about this backup is in a folder with that name.
            guard config.name.caseInsensitiveCompare(name) == .orderedSame else { throw BackupError("\(configPath(name)) isn't valid: “name” has to stay “\(name)”") }
            return config
        } catch let error as DecodingError {
            throw BackupError("\(configPath(name)) isn't valid: \(Self.explain(error))")
        }
    }

    /// People edit this file by hand, so this says where the mistake is.
    private static func explain(_ error: DecodingError) -> String {
        func name(_ path: [CodingKey]) -> String { "“\(path.filter { $0.intValue == nil }.map(\.stringValue).joined(separator: ", "))”" }
        switch error {
        case .keyNotFound(let key, let c): return "\(name(c.codingPath + [key])) is missing"
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .dataCorrupted(let c):
            if !c.codingPath.isEmpty { return "\(name(c.codingPath)) has a wrong value" }
            return (c.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey] as? String ?? c.debugDescription
        @unknown default: return "\(error)"
        }
    }

    public func save(_ config: BackupConfig) throws {
        try config.validate()
        try FileManager.default.createDirectory(atPath: folder(config.name), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Disk.writeAtomically(JSON.encoder(pretty: true).encode(config), to: configPath(config.name))
    }

    /// Tells this Mac apart from others that use the same share.
    func machineID() throws -> String {
        let file = folder("machine-id")
        if let data = FileManager.default.contents(atPath: file) { return String(decoding: data, as: UTF8.self) }
        let id = UUID().uuidString
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Disk.writeAtomically(Data(id.utf8), to: file)
        return id
    }

    /// The number that Apple gave this Mac.
    static let hardware: String? = {
        var id = [UInt8](repeating: 0, count: 16), wait = timespec(tv_sec: 5, tv_nsec: 0)
        return gethostuuid(&id, &wait) == 0 ? NSUUID(uuidBytes: id).uuidString : nil
    }()
}
