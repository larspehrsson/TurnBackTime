import Foundation

/// The Mac-specific parts of a file that don't fit in a catalog row: extended attributes
/// (which include Finder tags and resource forks) and access control lists.
struct ExtendedMetadata: Codable {
    var attributes: [String: Data] = [:]
    var acl: String?

    /// Set by macOS itself, not restorable, and different on every Mac or at every opening.
    private static let ignored: Set<String> = ["com.apple.provenance", "com.apple.macl", "com.apple.lastuseddate#PS"]

    static func read(_ path: String) throws -> ExtendedMetadata? {
        var result = ExtendedMetadata()
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        if size < 0 && errno != ENOTSUP && errno != EPERM { throw BackupError.posix("Can't read attributes of", path) }
        if size > 0 {
            var names = [CChar](repeating: 0, count: size + 1024)
            let used = listxattr(path, &names, names.count, XATTR_NOFOLLOW)
            guard used >= 0 else { throw BackupError.posix("Can't read attributes of", path) }
            for part in names[..<used].split(separator: 0) {
                let name = String(decoding: part.map(UInt8.init(bitPattern:)), as: UTF8.self)
                if ignored.contains(name) { continue }
                let length = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
                if length < 0 { continue }  // removed in the meantime, or protected by macOS
                var value = Data(count: length)
                let got = value.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, length, 0, XATTR_NOFOLLOW) }
                guard got >= 0 else { continue }
                value.count = got
                result.attributes[name] = value
            }
        }
        if let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) {
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            if let text = acl_to_text(acl, nil) {
                result.acl = String(cString: text)
                acl_free(text)
            }
        }
        return result.attributes.isEmpty && result.acl == nil ? nil : result
    }

    func apply(to path: String) -> [String] { applyAttributes(to: path) + applyACL(to: path) }

    func applyAttributes(to path: String) -> [String] {
        var problems: [String] = []
        for (name, value) in attributes {
            let ok = value.withUnsafeBytes { setxattr(path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
            if ok != 0 { problems.append("attribute \(name): \(String(cString: strerror(errno)))") }
        }
        return problems
    }

    func applyACL(to path: String) -> [String] {
        var problems: [String] = []
        if let text = acl {
            if let acl = acl_from_text(text) {
                if acl_set_link_np(path, ACL_TYPE_EXTENDED, acl) != 0 { problems.append("access list: \(String(cString: strerror(errno)))") }
                acl_free(UnsafeMutableRawPointer(acl))
            } else {
                problems.append("access list isn't valid")
            }
        }
        return problems
    }
}

enum FileTimes {
    static func set(_ path: String, modified: Int64, born: Int64) -> Bool {
        func spec(_ ns: Int64) -> timespec {
            var s = ns / 1_000_000_000, n = ns % 1_000_000_000
            if n < 0 { s -= 1; n += 1_000_000_000 }
            return timespec(tv_sec: Int(s), tv_nsec: Int(n))
        }
        var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), spec(modified)]
        guard utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        // After the modification time, because setting that can move the creation time.
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        var created = spec(born)
        _ = setattrlist(path, &list, &created, MemoryLayout<timespec>.size, UInt32(FSOPT_NOFOLLOW))
        return true
    }

    /// Flags a user can set: locked, hidden and so on. Others describe how macOS stored the
    /// file, such as "compressed", and don't apply to a restored copy.
    static func restorableFlags(_ flags: Int64) -> UInt32 {
        UInt32(truncatingIfNeeded: flags) & UInt32(UF_NODUMP | UF_IMMUTABLE | UF_APPEND | UF_OPAQUE | UF_HIDDEN)
    }
}
