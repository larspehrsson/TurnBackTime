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

    /// Understands "nas/storage", "smb://nas/storage" and "smb://lars@nas:445/storage".
    public init?(address: String, user: String = "") {
        var text = address.trimmingCharacters(in: .whitespaces)
        if !text.contains("://") { text = "smb://" + text }
        let parts = text.replacingOccurrences(of: " ", with: "%20")
        guard let url = URLComponents(string: parts), url.scheme?.lowercased() == "smb", let host = url.host, !host.isEmpty,
            let share = url.path.split(separator: "/").first.map(String.init) else { return nil }
        self.init(host: host, port: url.port, share: share, user: user.isEmpty ? url.user ?? "" : user)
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

    private static func mounts() -> [(point: String, from: String)] {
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

    private func isSame(_ other: NetworkShare) -> Bool {
        host.lowercased() == other.host.lowercased() && (port ?? 445) == (other.port ?? 445) && share.lowercased() == other.share.lowercased()
            && (user.isEmpty || user.lowercased() == other.user.lowercased())
    }

    public var mountPoint: String? {
        Self.mounts().first { Self.parse($0.from).map(isSame) ?? false }?.point
    }

    /// The share that a folder is on, or nil when it isn't on a network drive.
    public static func containing(_ folder: String) -> NetworkShare? {
        for m in mounts().sorted(by: { $0.point.count > $1.point.count }) where folder == m.point || folder.hasPrefix(m.point + "/") {
            guard var share = parse(m.from) else { return nil }
            share.path = String(folder.dropFirst(m.point.count).drop { $0 == "/" })
            return share
        }
        return nil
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

    /// Connects, unless that has been done already, and returns the folder where the share appears.
    @discardableResult
    public func connect(password: String) throws -> String {
        if let point = mountPoint { return point }
        guard let url else { throw BackupError("\(address) isn't a valid address") }
        let open = NSMutableDictionary(dictionary: [kNAUIOptionKey: kNAUIOptionNoUI])
        // "Soft": when the drive goes away, reading and writing fails instead of waiting forever.
        let mount = NSMutableDictionary(dictionary: [kNetFSSoftMountKey: true])
        var points: Unmanaged<CFArray>?
        let status = NetFSMountURLSync(url as CFURL, nil, user as CFString, password as CFString, open, mount, &points)
        let found = points?.takeRetainedValue() as? [String]
        guard status == 0 || status == EEXIST else { throw Self.failure(self, status) }
        guard let point = found?.first ?? mountPoint else { throw BackupError("Connected to \(address), but it doesn't show up on this Mac") }
        return point
    }

    private static func failure(_ s: NetworkShare, _ status: Int32) -> BackupError {
        switch status {
        case EAUTH, EACCES, EPERM: return BackupError("\(s.host) doesn't accept this login for \"\(s.share)\". Check the user name, the password and the name of the shared folder", code: EAUTH)
        case ENOENT, ENODEV, -6003, -5998: return BackupError("\(s.host) has no shared folder called \"\(s.share)\" for this user", code: status)
        case EHOSTUNREACH, EHOSTDOWN, ENETUNREACH, ENETDOWN, ETIMEDOUT, ECONNREFUSED, ECONNRESET:
            return BackupError("Can't reach \(s.host). Is it on, and is this Mac on the same network?", code: status)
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
