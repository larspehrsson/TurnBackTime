import XCTest
@testable import UltraBackupCore

final class NetworkTests: XCTestCase {
    func testAddresses() {
        for (text, host, port, share, user) in [
            ("nas/storage", "nas", nil, "storage", ""), ("smb://nas/storage", "nas", nil, "storage", ""),
            ("smb://lars@nas.local:4450/My Files/sub", "nas.local", 4450, "My Files", "lars"), (" smb://nas/My%20Files ", "nas", nil, "My Files", ""),
        ] as [(String, String, Int?, String, String)] {
            XCTAssertEqual(NetworkShare(address: text), NetworkShare(host: host, port: port, share: share, user: user), text)
        }
        for bad in ["", "nas", "smb://nas", "https://nas/x", "/Volumes/x"] { XCTAssertNil(NetworkShare(address: bad), bad) }
        XCTAssertEqual(NetworkShare(address: "smb://a@nas/x", user: "b")?.user, "b")
        XCTAssertNil(NetworkShare.containing("/Users"))
    }

    func testPasswordIsNotInTheSettings() throws {
        let s = try Sandbox()
        s.config.share = NetworkShare(host: "nas", share: "storage", user: "lars", path: "x/Test.ultrabackup")
        try s.home.saveNetworkPassword("hunter2", for: s.config.share!)
        XCTAssertEqual(try s.home.networkPassword(for: s.config.share!), "hunter2")
        _ = try s.create()
        XCTAssertFalse(try String(contentsOfFile: s.home.configPath("Test"), encoding: .utf8).contains("hunter2"))
        try s.backup()  // the folder is there, so nothing needs to be connected
    }

    /// Settings from before the login existed must still load.
    func testOlderSettings() throws {
        let old = #"{"destination":"/x/a.ultrabackup","exclude":[],"excludedPaths":[],"keepDays":30,"keepDeletedDays":180,"keepVersions":10,"name":"a","skipRegenerable":true,"sources":["/y"]}"#
        let config = try JSON.decoder().decode(BackupConfig.self, from: Data(old.utf8))
        XCTAssertEqual(config, BackupConfig(name: "a", destination: "/x/a.ultrabackup", sources: ["/y"], exclude: []))
        XCTAssertNil(config.share)
        XCTAssertFalse(config.followLinks)
        var new = config
        new.followLinks = true
        XCTAssertEqual(try JSON.decoder().decode(BackupConfig.self, from: JSON.encoder().encode(new)), new)
    }

    /// Needs a server: set ULTRABACKUP_TEST_SHARE to smb://user@host:port/share and
    /// ULTRABACKUP_TEST_PASSWORD. Mounts and unmounts it.
    func testRealServer() throws {
        let env = ProcessInfo.processInfo.environment
        guard let address = env["ULTRABACKUP_TEST_SHARE"], let password = env["ULTRABACKUP_TEST_PASSWORD"] else { throw XCTSkip("No server given") }
        var share = try XCTUnwrap(NetworkShare(address: address))
        XCTAssertNil(share.mountPoint)
        XCTAssertThrowsError(try share.connect(password: "wrong")) { print("wrong password:", $0) }
        XCTAssertThrowsError(try share.check(password: "wrong"))
        XCTAssertTrue(try share.check(password: password))
        XCTAssertNil(share.mountPoint, "checking leaves nothing connected")
        // macOS may still have the connection. Then we don't know, but must never say it works.
        XCTAssertNotEqual(try? share.check(password: "wrong"), true)
        var other = share
        other.share = "nothing-here"
        XCTAssertThrowsError(try other.connect(password: password)) { print("wrong share:", $0) }
        other = share
        other.port = 1
        XCTAssertThrowsError(try other.connect(password: password)) { print("no server:", $0) }

        let s = try Sandbox()
        let point = try share.connect(password: password)
        print("mounted at", point)
        XCTAssertEqual(share.mountPoint, point)
        XCTAssertEqual(NetworkShare.containing(point + "/a/b")?.path, "a/b")
        XCTAssertEqual(share.matching(point + "/a/b", at: point)?.path, "a/b")
        XCTAssertNil(share.matching("/Users", at: point))
        // macOS doesn't look at the password now, and we have to say so. Also under another name.
        XCTAssertFalse(try share.check(password: "wrong"))
        other = share
        other.host = "localhost"
        XCTAssertFalse(try other.check(password: password))
        XCTAssertEqual(share.mountPoint, point)
        s.config.destination = point + "/Test.ultrabackup"
        share.path = "Test.ultrabackup"
        s.config.share = share
        try s.write("a", "a")
        _ = try Repository.create(s.config, password: "x", home: s.home, iterations: 1000)
        XCTAssertEqual(unmount(point, 0), 0)
        XCTAssertThrowsError(try s.backup(), "no password saved yet") { print("no password:", $0) }
        try s.home.saveNetworkPassword(password, for: share)
        XCTAssertEqual(try s.backup().newFiles, 1, "connects by itself")
        XCTAssertNotNil(share.mountPoint)
        try s.assertRestores()
        try s.open().deleteEverything()
        XCTAssertEqual(unmount(share.mountPoint!, 0), 0)
    }
}
