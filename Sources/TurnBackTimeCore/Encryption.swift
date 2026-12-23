import CommonCrypto
import CryptoKit
import Foundation
import Security

/// How an encrypted backup stores its key: a random key does the encrypting, and the password
/// only locks that key. That way the password can change without rewriting the backup.
struct LockedKey: Codable {
    var kdf = "pbkdf2-hmac-sha256"
    var iterations: Int
    var salt: Data
    var key: Data  // nonce, encrypted key and tag

    static let defaultIterations = 1_000_000

    static func lock(_ master: SymmetricKey, password: String, repository: UUID, iterations: Int = defaultIterations) throws -> LockedKey {
        var salt = Data(count: 32)
        guard salt.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }) == errSecSuccess
        else { throw BackupError("Can't make a random key") }
        let wrapping = try derive(password, salt: salt, iterations: iterations)
        let sealed = try AES.GCM.seal(master.withUnsafeBytes { Data($0) }, using: wrapping, authenticating: repository.bytes)
        return LockedKey(iterations: iterations, salt: salt, key: sealed.combined!)
    }

    func unlock(password: String, repository: UUID) throws -> SymmetricKey {
        guard kdf == "pbkdf2-hmac-sha256", (100_000...100_000_000).contains(iterations) || iterations == 1000 && Self.allowWeakForTests
        else { throw BackupError("This backup needs a newer version of TurnBackTime") }
        let wrapping = try Self.derive(password, salt: salt, iterations: iterations)
        guard let box = try? AES.GCM.SealedBox(combined: key),
            let master = try? AES.GCM.open(box, using: wrapping, authenticating: repository.bytes)
        else { throw WrongPassword() }
        return SymmetricKey(data: master)
    }

    static var allowWeakForTests = false

    private static func derive(_ password: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        // The same password can be typed with different Unicode forms of é, ø and so on.
        let secret = Array(password.precomposedStringWithCanonicalMapping.utf8)
        var out = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { s in
            secret.withUnsafeBufferPointer { p in
                p.withMemoryRebound(to: CChar.self) {
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), $0.baseAddress, secret.count,
                                         s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &out, out.count)
                }
            }
        }
        guard status == kCCSuccess else { throw BackupError("Can't use this password") }
        return SymmetricKey(data: out)
    }
}

public struct WrongPassword: Error, CustomStringConvertible, LocalizedError {
    public var description: String { "The password isn't right" }
    public var errorDescription: String? { description }
}

public struct PasswordNeeded: Error, CustomStringConvertible, LocalizedError {
    public var description: String { "This backup is encrypted, and its key can't be read from the Keychain. Enter the password of the backup" }
    public var errorDescription: String? { description }
}

/// Encrypts everything that goes to the share, or passes it through for a backup without encryption.
struct Cipher {
    private struct Keys {
        var records: SymmetricKey
        var names: SymmetricKey
        var files: SymmetricKey
        var repository: Data
    }

    private let keys: Keys?
    static let none = Cipher(keys: nil)
    var isOn: Bool { keys != nil }

    private init(keys: Keys?) { self.keys = keys }

    init(master: SymmetricKey, repository: UUID) {
        func key(_ use: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: repository.bytes, info: Data("turnbacktime \(use)".utf8), outputByteCount: 32)
        }
        keys = Keys(records: key("records"), names: key("names"), files: key("files"), repository: repository.bytes)
    }

    /// Identifies contents. With encryption it depends on the key: a plain checksum would let
    /// anyone with access to the share check whether a known file is in the backup.
    func hash(_ content: Data) -> Data {
        guard let keys else { return sha256(content) }
        return Data(HMAC<SHA256>.authenticationCode(for: content, using: keys.names))
    }

    /// Compresses if that helps, then encrypts. Returns a header that matches.
    func pack(_ type: RecordType, _ content: Data, hash: Data) throws -> (RecordHeader, Data) {
        // Photos, video and archives hardly shrink; store those as they are.
        let small = try Zstd.compress(content)
        let useful = small.count < content.count - content.count / 32
        var header = RecordHeader(type: type, codec: useful ? .zstd : .raw, storedLength: 0, rawLength: Int64(content.count), hash: hash)
        var payload = useful ? small : content
        if let keys {
            payload = try AES.GCM.seal(payload, using: keys.records, authenticating: associated(header, keys)).combined!
        }
        header.storedLength = Int64(payload.count)
        return (header, payload)
    }

    /// The reverse of `pack`. Throws unless the result is exactly what was packed.
    func unpack(_ header: RecordHeader, _ payload: Data) throws -> Data {
        var data = payload
        if let keys {
            data = try AES.GCM.open(AES.GCM.SealedBox(combined: payload), using: keys.records, authenticating: associated(header, keys))
        }
        let content = header.codec == .raw ? data : try Zstd.decompress(data, size: Int(header.rawLength))
        guard Int64(content.count) == header.rawLength, hash(content) == header.hash else { throw BackupError("Damaged data") }
        return content
    }

    /// Ties the contents to their header and to this backup, so they can't be swapped around.
    private func associated(_ h: RecordHeader, _ keys: Keys) -> Data {
        var d = keys.repository
        d.append(h.type.rawValue)
        d.append(h.codec.rawValue)
        d.appendLE(h.rawLength)
        d.append(h.hash)
        return d
    }

    // MARK: Whole files, such as the catalog

    private static let fileMagic = Data("TBFILE01".utf8)
    private static let piece = 4 << 20

    /// Encrypts in pieces. Each piece knows its number and whether it is the last, so pieces
    /// can't be reordered, dropped or cut off unnoticed.
    func encryptFile(from source: String, to target: String, use: String) throws {
        guard let keys else { throw BackupError("No key") }
        let input = try File(source, O_RDONLY), output = try File(target, O_WRONLY | O_CREAT | O_TRUNC)
        let id = UUID().bytes
        try output.write(Self.fileMagic + id)
        let size = try input.size()
        var offset: Int64 = 0, index: Int64 = 0
        repeat {
            let data = try input.read(at: offset, count: Int(min(Int64(Self.piece), size - offset)))
            offset += Int64(data.count)
            guard !data.isEmpty || size == 0 else { throw BackupError("\(source) changed while being read") }
            let aad = Self.pieceData(keys, use, id, index, last: offset >= size)
            try output.write(AES.GCM.seal(data, using: keys.files, authenticating: aad).combined!)
            index += 1
        } while offset < size
        try output.sync()
    }

    func decryptFile(from source: String, to target: String, use: String) throws {
        guard let keys else { throw BackupError("No key") }
        let input = try File(source, O_RDONLY), output = try File(target, O_WRONLY | O_CREAT | O_TRUNC)
        let start = try input.read(at: 0, count: 24)
        guard start.count == 24, start.prefix(8) == Self.fileMagic else { throw BackupError("\(source) is damaged") }
        let size = try input.size()
        var offset: Int64 = 24, index: Int64 = 0
        repeat {
            let data = try input.read(at: offset, count: Int(min(Int64(Self.piece + 28), size - offset)))
            offset += Int64(data.count)
            let aad = Self.pieceData(keys, use, Data(start[8..<24]), index, last: offset >= size)
            guard let box = try? AES.GCM.SealedBox(combined: data), let plain = try? AES.GCM.open(box, using: keys.files, authenticating: aad)
            else { throw BackupError("\(source) is damaged") }
            try output.write(plain)
            index += 1
        } while offset < size
    }

    private static func pieceData(_ keys: Keys, _ use: String, _ id: Data, _ index: Int64, last: Bool) -> Data {
        var d = keys.repository + Data(use.utf8) + id
        d.appendLE(index)
        d.append(last ? 1 : 0)
        return d
    }

    func sealSettings(_ data: Data) throws -> Data {
        guard let keys else { return data }
        return try AES.GCM.seal(data, using: keys.files, authenticating: keys.repository + Data("settings".utf8)).combined!
    }

    func openSettings(_ data: Data) throws -> Data {
        guard let keys else { return data }
        guard let box = try? AES.GCM.SealedBox(combined: data),
            let plain = try? AES.GCM.open(box, using: keys.files, authenticating: keys.repository + Data("settings".utf8))
        else { throw BackupError("The settings on the share are damaged") }
        return plain
    }
}

/// Remembers keys and passwords on this Mac, so backups can run unattended.
protocol KeyStore {
    func read(_ account: String) throws -> Data?
    func save(_ data: Data, as account: String, label: String) throws
    func delete(_ account: String)
    func exists(_ account: String) -> Bool
}

extension KeyStore {
    func key(for repository: UUID) throws -> SymmetricKey? { try read(repository.uuidString).map { SymmetricKey(data: $0) } }

    func save(_ key: SymmetricKey, for repository: UUID, name: String) throws {
        try save(key.withUnsafeBytes { Data($0) }, as: repository.uuidString, label: "TurnBackTime key for \(name)")
    }
}

struct KeychainStore: KeyStore {
    static let service = "TurnBackTime"

    private func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service, kSecAttrAccount: account]
    }

    /// Nil when there is nothing, and also when macOS or the user doesn't let us have it. In
    /// both cases the way out is the same: ask for the password.
    func read(_ account: String) throws -> Data? {
        var q = query(account)
        q[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound, errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed: return nil
        default: throw Self.failure("read from", status)
        }
    }

    /// Replaces rather than updates, because what is there may belong to another build that
    /// doesn't let us change it.
    func save(_ data: Data, as account: String, label: String) throws {
        delete(account)
        var q = query(account)
        q[kSecAttrLabel] = label
        q[kSecValueData] = data
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw Self.failure("save in", status) }
    }

    func delete(_ account: String) { SecItemDelete(query(account) as CFDictionary) }

    func exists(_ account: String) -> Bool { SecItemCopyMatching(query(account) as CFDictionary, nil) == errSecSuccess }

    private static func failure(_ what: String, _ status: OSStatus) -> BackupError {
        BackupError("Can't \(what) the Keychain: \(SecCopyErrorMessageString(status, nil) as String? ?? "error") (\(status))")
    }
}

/// Used when TURNBACK_HOME points somewhere else, for tests: the Keychain is left alone.
struct FileKeyStore: KeyStore {
    let folder: String

    private func file(_ account: String) -> String {
        folder + "/" + account.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-")))! + ".key"
    }

    func read(_ account: String) throws -> Data? { FileManager.default.contents(atPath: file(account)) }

    func save(_ data: Data, as account: String, label: String) throws {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Disk.writeAtomically(data, to: file(account))
    }

    func delete(_ account: String) { unlink(file(account)) }
    func exists(_ account: String) -> Bool { Disk.exists(file(account)) }
}
