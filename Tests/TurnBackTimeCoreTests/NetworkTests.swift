import XCTest
@testable import TurnBackTimeCore

final class NetworkTests: XCTestCase {
    func testAddresses() {
        for (text, host, port, share, user, path) in [
            ("nas/storage", "nas", nil, "storage", "", ""), ("smb://nas/storage/", "nas", nil, "storage", "", ""),
            ("smb://lars@nas.local:4450/My Files/sub/a b", "nas.local", 4450, "My Files", "lars", "sub/a b"), (" smb://nas/My%20Files ", "nas", nil, "My Files", "", ""),
        ] as [(String, String, Int?, String, String, String)] {
            XCTAssertEqual(NetworkShare(address: text), NetworkShare(host: host, port: port, share: share, user: user, path: path), text)
        }
        for bad in ["", "nas", "smb://nas", "https://nas/x", "/Volumes/x", "nas/storage/../x"] { XCTAssertNil(NetworkShare(address: bad), bad) }
        XCTAssertEqual(NetworkShare(address: "smb://a@nas/x", user: "b")?.user, "b")
        XCTAssertNil(NetworkShare.containing("/Users"))
    }

    /// macOS connects to a shared folder only once, and says no more than "File exists".
    func testConnectedInAnotherWay() {
        let mounts = [(point: "/Volumes/storage", from: "//lars@nas/storage"), (point: "/Volumes/My Files", from: "//guest:@nas/My%20Files"),
                      (point: "/Volumes/sub", from: "//lars@nas/other/sub")]
        func obstacle(_ address: String, _ user: String, refused: Bool = false) -> String? {
            NetworkShare(address: address, user: user)!.obstacle(among: mounts, refused: refused).map { "\($0)" }
        }
        XCTAssertNil(obstacle("nas/storage", "lars"))
        XCTAssertNil(obstacle("NAS/Storage/x", "Lars"))
        XCTAssertEqual(obstacle("nas/storage/x", "larsp"), "This Mac is already connected to nas/storage as “lars”. Use that user name, or eject it in Finder first")
        XCTAssertEqual(obstacle("nas/My Files", "lars")?.contains("as a guest"), true)
        XCTAssertNil(obstacle("nas.local/storage", "lars"), "could be another server")
        XCTAssertEqual(obstacle("nas.local/storage", "lars", refused: true)?.contains("with the address nas."), true)
        XCTAssertNil(obstacle("nas/other", "lars"))
        XCTAssertEqual(obstacle("nas/other", "lars", refused: true)?.contains("in another way"), true)

        for (address, user) in [("nas/storage/x", "lars"), ("nas/new", "lars"), ("eve@nas/storage", "eve"), ("nas", nil), ("other/storage", nil)] {
            XCTAssertEqual(NetworkShare.user(for: address, among: mounts), user, address)
        }
        XCTAssertNil(NetworkShare.user(for: "nas/My Files", among: [mounts[1]]), "a guest isn't a user to suggest")
    }

    /// The folder is there, so nothing gets connected, and everything happens as whoever is.
    func testConnectedAsSomebodyElse() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["TURNBACK_TEST_SHARE"] != nil, "a real server decides itself who may write")
        let s = try Sandbox()
        s.config.share = NetworkShare(host: "nas", share: "storage", user: "lars", path: "Test.turnbacktime")
        _ = try s.create()
        try s.write("a", "a")
        defer { NetworkShare.mountsForTests = nil }
        func message(_ from: String?) -> String {
            NetworkShare.mountsForTests = from.map { [(point: s.share, from: $0)] } ?? []
            do { try s.backup() } catch { return "\(error)" }
            return "it worked"
        }

        // Who may write there may also make a backup, whatever the login is.
        XCTAssertEqual(message("//larsp@nas/storage"), "it worked")
        try s.write("b", "b")

        XCTAssertEqual(chmod(s.destination, 0o555), 0)
        let refused = "This Mac is connected to nas/storage as “larsp”, and the server doesn't let that user write to this backup"
        XCTAssertEqual(message("//larsp@nas/storage"), refused + ". Eject “storage” in Finder, and TurnBackTime connects as “lars”")
        XCTAssertEqual(message("//guest:@nas/storage").contains("as a guest, and the server"), true)
        XCTAssertEqual(message("//Lars@nas/storage").contains("Allow it on the server"), true, "ejecting doesn't help the same user")
        XCTAssertEqual(message(nil), "Can't open \(s.destination)/lock: Permission denied", "not a network drive")
        s.config.share = nil
        XCTAssertEqual(message("//larsp@nas/storage"), refused + ". Allow it on the server, or eject “storage” in Finder and connect as another user")

        // Not even allowed to look.
        XCTAssertEqual(chmod(s.destination, 0o755), 0)
        XCTAssertEqual(chmod(s.destination + "/" + RepositoryInfo.fileName, 0), 0)
        XCTAssertEqual(message("//larsp@nas/storage").contains("doesn't let that user read this backup"), true)
        XCTAssertEqual(chmod(s.destination + "/" + RepositoryInfo.fileName, 0o644), 0)
        XCTAssertEqual(message("//larsp@nas/storage"), "it worked")
    }

    func testSavedLoginIsNotInUse() {
        defer { NetworkShare.mountsForTests = nil }
        NetworkShare.mountsForTests = [(point: "/Volumes/storage", from: "//larsp@nas/storage")]
        func other(_ address: String, _ user: String) -> String? { NetworkShare(address: address, user: user)!.otherUserConnected }
        XCTAssertEqual(other("nas/storage/x", "lars"), "This Mac is connected to nas/storage as “larsp” now. Eject it in Finder, and TurnBackTime connects as “lars”")
        XCTAssertNil(other("nas/storage/x", "LarsP"))
        XCTAssertNil(other("nas/storage/x", ""))
        XCTAssertNil(other("nas/media", "lars"))
        NetworkShare.mountsForTests = []
        XCTAssertNil(other("nas/storage/x", "lars"))
    }

    func testFolderInTheAddress() throws {
        let s = try Sandbox()
        try s.write("file", "x")
        var share = NetworkShare(address: "nas/storage/a/b c")!
        XCTAssertNil(try share.folder(at: s.source))
        XCTAssertEqual(try share.createFolder(at: s.source), s.source + "/a/b c")
        XCTAssertEqual(try share.folder(at: s.source), s.source + "/a/b c")
        share.path = "file"
        XCTAssertThrowsError(try share.folder(at: s.source)) { XCTAssertTrue("\($0)".contains("is a file"), "\($0)") }
        XCTAssertThrowsError(try share.createFolder(at: s.source))
        share.path = ""
        XCTAssertEqual(try share.folder(at: s.source), s.source)
    }

    func testPasswordIsNotInTheSettings() throws {
        let s = try Sandbox()
        s.config.share = NetworkShare(host: "nas", share: "storage", user: "lars", path: "x/Test.turnbacktime")
        try s.home.saveNetworkPassword("hunter2", for: s.config.share!)
        XCTAssertEqual(try s.home.networkPassword(for: s.config.share!), "hunter2")
        _ = try s.create()
        XCTAssertFalse(try String(contentsOfFile: s.home.configPath("Test"), encoding: .utf8).contains("hunter2"))
        try s.backup()  // the folder is there, so nothing needs to be connected
    }

    /// Settings from before the login existed must still load.
    func testOlderSettings() throws {
        let old = #"{"destination":"/x/a.turnbacktime","exclude":[],"excludedPaths":[],"keepDays":30,"keepDeletedDays":180,"keepVersions":10,"name":"a","skipRegenerable":true,"sources":["/y"]}"#
        let config = try JSON.decoder().decode(BackupConfig.self, from: Data(old.utf8))
        XCTAssertEqual(config, BackupConfig(name: "a", destination: "/x/a.turnbacktime", sources: ["/y"], exclude: []))
        XCTAssertNil(config.share)
        XCTAssertFalse(config.followLinks)
        XCTAssertFalse(config.useGitignore)
        var new = config
        new.followLinks = true
        XCTAssertEqual(try JSON.decoder().decode(BackupConfig.self, from: JSON.encoder().encode(new)), new)
    }

    /// Needs a server: set TURNBACK_TEST_SHARE to smb://user@host:port/share and
    /// TURNBACK_TEST_PASSWORD. Mounts and unmounts it.
    func testRealServer() throws {
        let env = ProcessInfo.processInfo.environment
        guard let address = env["TURNBACK_TEST_SHARE"], let password = env["TURNBACK_TEST_PASSWORD"] else { throw XCTSkip("No server given") }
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
        s.config.destination = point + "/Test.turnbacktime"
        share.path = "Test.turnbacktime"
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
