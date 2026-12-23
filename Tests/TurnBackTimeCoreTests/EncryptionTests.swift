import CryptoKit
import XCTest
@testable import TurnBackTimeCore

final class EncryptionTests: XCTestCase {
    /// From the moment it is made, not from the first backup on.
    func testKnownToBeEncryptedBeforeTheFirstBackup() throws {
        let s = try Sandbox()
        XCTAssertTrue(try s.create().isEncrypted)
        XCTAssertTrue(try s.open().isEncrypted, "in a new process")

        // Somebody puts a plain backup in its place, before anything was backed up.
        let other = try Sandbox()
        other.password = nil
        XCTAssertFalse(try other.create().isEncrypted)
        XCTAssertFalse(try other.open().isEncrypted)
        try FileManager.default.removeItem(atPath: s.destination)
        try FileManager.default.copyItem(atPath: other.destination, toPath: s.destination)
        try s.write("a", "secret")
        XCTAssertThrowsError(try s.backup()) { XCTAssertTrue("\($0)".contains("another backup"), "\($0)") }
        // And says that it is ours.
        let file = URL(fileURLWithPath: s.destination + "/repository.json"), ours = try XCTUnwrap(FileManager.default.contents(atPath: s.home.folder("Test") + "/encrypted"))
        var info = try JSON.decoder().decode(RepositoryInfo.self, from: Data(contentsOf: file))
        info.id = try XCTUnwrap(UUID(uuidString: String(decoding: ours, as: UTF8.self)))
        try JSON.encoder().encode(info).write(to: file)
        XCTAssertThrowsError(try s.backup()) { XCTAssertTrue("\($0)".contains("used to be encrypted"), "\($0)") }
        XCTAssertEqual(try s.dataFiles(), [])
    }

    func testNothingReadableOnTheShare() throws {
        let secret = "TOP-SECRET-CONTENT-0123456789"
        for encrypted in [true, false] {
            let s = try Sandbox()
            if !encrypted { s.password = nil }
            try s.write("secret-file-name.txt", secret)
            _ = try s.create()
            try s.backup()
            var all = Data()
            for f in try Disk.list(s.destination) { all += try Data(contentsOf: URL(fileURLWithPath: s.destination + "/" + f)) }
            for text in [secret, "secret-file-name", s.source] {
                // The catalog and lists are compressed, so only check for what is stored as it is.
                let found = all.range(of: Data(text.utf8)) != nil
                if encrypted { XCTAssertFalse(found, text) } else if text == secret { XCTAssertTrue(found, "this test must be able to find it") }
            }
            XCTAssertEqual(all.range(of: sha256(Data(secret.utf8))) == nil, encrypted, "a checksum gives away which file it is")
            try s.assertRestores()
        }
    }

    func testPassword() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        _ = try s.create()
        try s.backup()
        func newMac() throws { try FileManager.default.removeItem(atPath: s.home.path) }
        try newMac()
        XCTAssertThrowsError(try Repository.connect(to: s.destination, home: s.home)) { XCTAssertTrue($0 is PasswordNeeded) }
        XCTAssertThrowsError(try Repository.connect(to: s.destination, password: "wrong", home: s.home)) { XCTAssertTrue($0 is WrongPassword) }
        // é as one character or as two: the same password.
        s.password = "cafe\u{301}"
        let repo = try Repository.connect(to: s.destination, password: "correct hørse", home: s.home)
        try repo.changePassword(to: "caf\u{e9}", iterations: 1000)
        try s.backup()
        try newMac()
        XCTAssertThrowsError(try Repository.connect(to: s.destination, password: "correct hørse", home: s.home))
        _ = try s.connect()
        try s.assertRestores()
    }

    func testKeychain() throws {
        // The user that builds the releases never logs in, and macOS would wait for it to.
        var session = SecuritySessionId(), attributes = SessionAttributeBits()
        guard SessionGetInfo(callerSecuritySession, &session, &attributes) == errSecSuccess, attributes.contains(.sessionHasGraphicAccess) else {
            throw XCTSkip("needs a user who is logged in")
        }
        let store = KeychainStore(), id = UUID()
        defer { store.delete(id.uuidString) }
        XCTAssertNil(try store.key(for: id))
        for _ in 0..<2 {  // adding, then replacing
            let key = SymmetricKey(size: .bits256)
            try store.save(key, for: id, name: "Test")
            XCTAssertEqual(try store.key(for: id), key)
        }
    }

    func testEncryptedBackupCannotBeSwappedForAPlainOne() throws {
        let s = try Sandbox()
        try s.write("a", "a")
        _ = try s.create()
        try s.backup()
        let file = s.destination + "/" + RepositoryInfo.fileName
        var info = try JSON.decoder().decode(RepositoryInfo.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
        info.encryption = "none"
        info.lockedKey = nil
        try JSON.encoder().encode(info).write(to: URL(fileURLWithPath: file))
        try s.write("a", "new secret")
        XCTAssertThrowsError(try s.backup())
    }

    func testRecordsCannotBeChangedOrMoved() throws {
        let master = SymmetricKey(size: .bits256), id = UUID()
        let c = Cipher(master: master, repository: id)
        let content = Data("hello hello hello hello hello hello".utf8)
        let (header, payload) = try c.pack(.object, content, hash: c.hash(content))
        XCTAssertEqual(try c.unpack(header, payload), content)
        for i in payload.indices {
            var p = payload
            p[i] ^= 1
            XCTAssertThrowsError(try c.unpack(header, p))
        }
        var other = header
        other.type = .list
        XCTAssertThrowsError(try c.unpack(other, payload))
        XCTAssertThrowsError(try Cipher(master: master, repository: UUID()).unpack(header, payload))
        XCTAssertThrowsError(try Cipher(master: SymmetricKey(size: .bits256), repository: id).unpack(header, payload))
        XCTAssertNotEqual(try c.pack(.object, content, hash: c.hash(content)).1, payload, "never the same twice")
    }

    func testEncryptedFilesCannotBeCutOrReordered() throws {
        let s = try Sandbox()
        let c = Cipher(master: SymmetricKey(size: .bits256), repository: UUID())
        let plain = s.root + "/plain", sealed = s.root + "/sealed", back = s.root + "/back"
        let piece = 4 << 20
        for size in [0, 1, piece - 1, piece, piece + 1, piece * 2] {
            let data = random(size)
            try data.write(to: URL(fileURLWithPath: plain))
            try c.encryptFile(from: plain, to: sealed, use: "x")
            try c.decryptFile(from: sealed, to: back, use: "x")
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: back)), data)
            XCTAssertThrowsError(try c.decryptFile(from: sealed, to: back, use: "y"))
        }
        let whole = try Data(contentsOf: URL(fileURLWithPath: sealed))
        let first = whole[24..<24 + piece + 28], second = whole[(24 + piece + 28)...]
        for bad in [whole.prefix(24) + first, whole.prefix(24) + second + first, whole.prefix(24), whole.dropLast()] {
            try Data(bad).write(to: URL(fileURLWithPath: sealed))
            XCTAssertThrowsError(try c.decryptFile(from: sealed, to: back, use: "x"))
        }
    }
}
