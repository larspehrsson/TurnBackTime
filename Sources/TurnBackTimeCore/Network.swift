import Foundation
import NetFS

/// A shared folder on a network drive that TurnBackTime can connect to by itself. The password
/// isn't part of it: that is in the Keychain.
public struct NetworkShare: Codable, Equatable {
    public var host: String
    public var port: Int?
    public var share: String
    public var user: String
    /// Where the backup is, inside the shared folder.
    public var path: String

    public init(host: String, port: Int? = nil, share: String, user: String, path: String = "") {
        self.host = host
        self.port = port
        self.share = share
        self.user = user
        self.path = path
    }

    /// Understands "nas/storage", "smb://nas/storage" and "smb://lars@nas:445/storage/folder".
    public init?(address: String, user: String = "") {
        var text = address.trimmingCharacters(in: .whitespaces)
        if !text.contains("://") { text = "smb://" + text }
        let parts = text.replacingOccurrences(of: " ", with: "%20")
        guard let url = URLComponents(string: parts), url.scheme?.lowercased() == "smb", let host = url.host, !host.isEmpty,
            case let folders = url.path.split(separator: "/"), let share = folders.first, !folders.contains(".."), !folders.contains(".") else { return nil }
        self.init(host: host, port: url.port, share: String(share), user: user.isEmpty ? url.user ?? "" : user, path: folders.dropFirst().joined(separator: "/"))
    }

    public var address: String { "smb://\(host)\(port.map { ":\($0)" } ?? "")/\(share)" }
    var account: String { "smb://\(user)@\(host)\(port.map { ":\($0)" } ?? "")" }

    var url: URL? {
        var c = URLComponents()
        c.scheme = "smb"
        c.host = host
        c.port = port
        c.path = "/" + share
        return c.url
    }

    // MARK: What is connected now

    typealias Mount = (point: String, from: String)

    /// For tests: what is connected, instead of asking macOS.
    static var mountsForTests: [Mount]?

    private static func mounts() -> [Mount] {
        if let mountsForTests { return mountsForTests }
        var list: UnsafeMutablePointer<statfs>?
        // MNT_NOWAIT: a drive that doesn't answer must not hang us here.
        let n = getmntinfo_r_np(&list, MNT_NOWAIT)
        defer { free(list) }
        return (0..<Int(max(0, n))).compactMap { i in
            var s = list![i]
            func text<T>(_ field: inout T) -> String { withUnsafePointer(to: &field) { $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) } } }
            guard text(&s.f_fstypename) == "smbfs" else { return nil }
            let point = text(&s.f_mntonname)
            return point.contains("/" + checkPrefix) ? nil : (point, text(&s.f_mntfromname))
        }
    }

    /// macOS lists a share as "//lars@nas/storage".
    private static func parse(_ from: String) -> NetworkShare? { NetworkShare(address: "smb:" + from) }

    private func isSameServer(_ other: NetworkShare) -> Bool { host.lowercased() == other.host.lowercased() && (port ?? 445) == (other.port ?? 445) }

    /// Whether `mounted` is this shared folder, for any user. Finder can also connect to only a
    /// folder in it, which isn't the same.
    private func isSameShare(_ mounted: NetworkShare) -> Bool {
        isSameServer(mounted) && share.lowercased() == mounted.share.lowercased() && mounted.path.isEmpty
    }

    private func isSame(_ mounted: NetworkShare) -> Bool { isSameShare(mounted) && (user.isEmpty || user.lowercased() == mounted.user.lowercased()) }

    public var mountPoint: String? {
        Self.mounts().first { Self.parse($0.from).map(isSame) ?? false }?.point
    }

    /// The user to suggest for an address: the one in it, or the one this Mac is connected as.
    public static func user(for address: String) -> String? { user(for: address, among: mounts()) }

    static func user(for address: String, among mounts: [Mount]) -> String? {
        guard let wanted = NetworkShare(address: address) else { return nil }
        if !wanted.user.isEmpty { return wanted.user }
        let connected = mounts.compactMap { parse($0.from) }.filter { !$0.isGuest }
        return (connected.first(where: wanted.isSameShare) ?? connected.first(where: wanted.isSameServer))?.user
    }

    public var isGuest: Bool { user.isEmpty || user.lowercased() == "guest" }

    /// Why macOS won't connect: it doesn't connect to the same shared folder twice, whoever the
    /// user is and whatever the server is called. Nil when nothing here stands in the way.
    func obstacle(among mounts: [Mount], refused: Bool = false) -> BackupError? {
        let connected = mounts.compactMap { Self.parse($0.from) }
        if connected.contains(where: isSame) { return nil }
        if let other = connected.first(where: isSameShare) {
            return BackupError(other.isGuest
                ? "This Mac is already connected to \(host)/\(share) as a guest. Eject it in Finder first, and try again"
                : "This Mac is already connected to \(host)/\(share) as “\(other.user)”. Use that user name, or eject it in Finder first", code: EEXIST)
        }
        // Only macOS knows whether another name is the same server.
        guard refused else { return nil }
        if let other = connected.first(where: { !isSameServer($0) && share.lowercased() == $0.share.lowercased() }) {
            return BackupError("This Mac is already connected to “\(share)”, with the address \(other.host). Use that address, or eject it in Finder first", code: EEXIST)
        }
        return BackupError("This Mac is already connected to \(host)/\(share) in another way. Eject it in Finder first, and try again", code: EEXIST)
    }

    /// Tells when the shared folder is connected as somebody else than the user of this login. macOS
    /// connects to it only once, so until it is ejected everything happens as that other user, also
    /// what TurnBackTime does. Nil when there is nothing to tell.
    public var otherUserConnected: String? {
        guard !user.isEmpty, let other = Self.mounts().compactMap({ Self.parse($0.from) }).first(where: isSameShare), !isSame(other) else { return nil }
        return "This Mac is connected to \(host)/\(share) \(other.asUser) now. Eject it in Finder, and TurnBackTime connects \(asUser)"
    }

    private var asUser: String { isGuest ? "as a guest" : "as “\(user)”" }

    /// Why the server refuses something in the backup at `folder`: that depends on who is connected,
    /// and that isn't always the user of `login`, for example after connecting in Finder. Nil when the
    /// folder isn't on a network drive.
    static func refusal(to action: String, _ folder: String, login: NetworkShare?) -> BackupError? {
        guard let now = containing(folder) else { return nil }
        let place = "\(now.host)/\(now.share)"
        let problem = "This Mac is connected to \(place) \(now.asUser), and the server doesn't let that user \(action) this backup"
        if let login, !login.user.isEmpty, login.user.lowercased() != now.user.lowercased() {
            return BackupError("\(problem). Eject “\(now.share)” in Finder, and TurnBackTime connects \(login.asUser)", code: EACCES)
        }
        return BackupError("\(problem). Allow it on the server, or eject “\(now.share)” in Finder and connect as another user", code: EACCES)
    }

    /// The share that a folder is on, or nil when it isn't on a network drive.
    public static func containing(_ folder: String) -> NetworkShare? {
        for m in mounts().sorted(by: { $0.point.count > $1.point.count }) where folder == m.point || folder.hasPrefix(m.point + "/") {
            guard var share = parse(m.from) else { return nil }
            share.path = [share.path, String(folder.dropFirst(m.point.count).drop { $0 == "/" })].filter { !$0.isEmpty }.joined(separator: "/")
            return share
        }
        return nil
    }

    /// The folder that the address leads to, when the share is at `point`. Nil when it isn't there.
    public func folder(at point: String) throws -> String? {
        let folder = path.isEmpty ? point : Disk.join(point, path)
        var s = stat()
        guard stat(folder, &s) == 0 else {
            if errno == ENOENT { return nil }
            throw BackupError.posix("open", folder)
        }
        guard s.st_mode & S_IFMT == S_IFDIR else { throw BackupError("“\(path)” on \(host)/\(share) is a file, not a folder") }
        return folder
    }

    public func createFolder(at point: String) throws -> String {
        let folder = Disk.join(point, path)
        do { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) } catch {
            throw BackupError("Can't create “\(path)” on \(host)/\(share): \(error.localizedDescription)")
        }
        return folder
    }

    /// This share with the path of a folder on it, or nil when the folder is somewhere else.
    /// `point` is what `connect` returned.
    public func matching(_ folder: String, at point: String) -> NetworkShare? {
        guard folder == point || folder.hasPrefix(point + "/") else { return nil }
        var share = self
        share.path = String(folder.dropFirst(point.count).drop { $0 == "/" })
        return share
    }

    /// Tries the login on a connection of its own, also when the share is connected already.
    /// A wrong password should come out now, not when the first unattended backup needs it.
    ///
    /// False means that it couldn't be tried. When this Mac is connected to the server, or was
    /// until just now, macOS uses that connection again and never looks at the password. The
    /// only sure sign of that is that a made-up password works too.
    @discardableResult
    public func check(password: String) throws -> Bool {
        do {
            try tryLogin(UUID().uuidString)
            return false
        } catch let error as BackupError where error.code == EAUTH {
            try tryLogin(password)
            return true
        }
    }

    private func tryLogin(_ password: String) throws {
        guard let url else { throw BackupError("\(address) isn't a valid address") }
        // macOS refuses to connect at a path with a symbolic link in it, as /var is.
        let folder = Disk.join(Disk.resolve(NSTemporaryDirectory()) ?? "/private/tmp", Self.checkPrefix + UUID().uuidString)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { rmdir(folder) }
        let open = NSMutableDictionary(dictionary: [kNAUIOptionKey: kNAUIOptionNoUI, kNetFSForceNewSessionKey: true])
        let mount = NSMutableDictionary(dictionary: [kNetFSSoftMountKey: true, kNetFSMountAtMountDirKey: true, kNetFSAllowSubMountsKey: true,
                                                     kNetFSMountFlagsKey: MNT_DONTBROWSE | MNT_RDONLY])
        var points: Unmanaged<CFArray>?
        let status = NetFSMountURLSync(url as CFURL, URL(fileURLWithPath: folder) as CFURL, user as CFString, password as CFString, open, mount, &points)
        points?.release()
        guard status == 0 else { throw Self.failure(self, status) }
        if unmount(folder, 0) != 0 { unmount(folder, MNT_FORCE) }
    }

    private static let checkPrefix = "turnbacktime-check-"

    /// Checks the login and connects. Tells whether the password could be tried, and where the
    /// share appears.
    public func logIn(password: String) throws -> (tested: Bool, point: String) {
        // First, because the server may refuse a user that macOS wouldn't connect anyway.
        if let obstacle = obstacle(among: Self.mounts()) { throw obstacle }
        return (try check(password: password), try connect(password: password))
    }

    /// Connects, unless that has been done already, and returns the folder where the share appears.
    @discardableResult
    public func connect(password: String) throws -> String {
        if let point = mountPoint { return point }
        if let obstacle = obstacle(among: Self.mounts()) { throw obstacle }
        guard let url else { throw BackupError("\(address) isn't a valid address") }
        let open = NSMutableDictionary(dictionary: [kNAUIOptionKey: kNAUIOptionNoUI])
        // "Soft": when the drive goes away, reading and writing fails instead of waiting forever.
        let mount = NSMutableDictionary(dictionary: [kNetFSSoftMountKey: true])
        var points: Unmanaged<CFArray>?
        let status = NetFSMountURLSync(url as CFURL, nil, user as CFString, password as CFString, open, mount, &points)
        let found = points?.takeRetainedValue() as? [String]
        guard status == 0 || status == EEXIST else { throw Self.failure(self, status) }
        if let point = found?.first ?? mountPoint { return point }
        throw obstacle(among: Self.mounts(), refused: status == EEXIST)
            ?? BackupError("Connected to \(address), but macOS doesn't say where. Connect to it in Finder first, and try again")
    }

    private static func failure(_ s: NetworkShare, _ status: Int32) -> BackupError {
        switch status {
        case EAUTH, EACCES, EPERM: return BackupError("\(s.host) doesn't accept “\(s.user)” with this password, or doesn't let that user open “\(s.share)”", code: EAUTH)
        case ENETFSACCOUNTRESTRICTED: return BackupError("\(s.host) doesn't let “\(s.user)” log in now. The account may be switched off or restricted", code: EAUTH)
        case ENETFSPWDNEEDSCHANGE, ENETFSPWDPOLICY: return BackupError("\(s.host) wants “\(s.user)” to choose a new password first", code: EAUTH)
        case ENETFSNOAUTHMECHSUPP, ENETFSNOPROTOVERSSUPP:
            return BackupError("\(s.host) only offers ways to connect that macOS doesn't support. Switch on SMB 2 or 3 there", code: status)
        case ECONNREFUSED: return BackupError("\(s.host) is there, but doesn't accept connections. Is file sharing (SMB) switched on?", code: status)
        case ENOENT, ENODEV, -6003, -5998: return BackupError("\(s.host) has no shared folder called “\(s.share)” for “\(s.user)”", code: status)
        case EHOSTUNREACH, EHOSTDOWN, ENETUNREACH, ENETDOWN, ETIMEDOUT, ECONNRESET:
            return BackupError("Can't reach \(s.host). Is the name right, is it on, and is this Mac on the same network?", code: status)
        default:
            let reason = status > 0 ? String(cString: strerror(status)) : "error \(status)"
            return BackupError("Can't connect to \(s.address): \(reason)", code: status)
        }
    }
}

extension Home {
    public func networkPassword(for share: NetworkShare) throws -> String? {
        try keys.read(share.account).map { String(decoding: $0, as: UTF8.self) }
    }

    public func hasNetworkPassword(for share: NetworkShare) -> Bool { keys.exists(share.account) }

    public func saveNetworkPassword(_ password: String, for share: NetworkShare) throws {
        try keys.save(Data(password.utf8), as: share.account, label: "TurnBackTime login for \(share.host)")
    }

    /// Deletes the password, unless another backup connects with it too.
    public func dropNetworkPassword(for share: NetworkShare, usedBy name: String) {
        let others = names().filter { $0 != name }.compactMap { try? load($0).share?.account }
        if !others.contains(share.account) { keys.delete(share.account) }
    }
}
