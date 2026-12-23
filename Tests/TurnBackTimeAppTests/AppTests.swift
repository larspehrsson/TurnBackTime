import SwiftUI
import XCTest
@testable import TurnBackTimeApp
@testable import TurnBackTimeCore

final class AppTests: XCTestCase {
    private var root = ""
    private var source: String { root + "/source" }

    override func setUpWithError() throws {
        LockedKey.allowWeakForTests = true
        root = Disk.resolve(NSTemporaryDirectory())! + "/turnbacktime-app-\(UUID().uuidString)"
        for d in ["source/folder", "share"] { try FileManager.default.createDirectory(atPath: root + "/" + d, withIntermediateDirectories: true) }
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: root) }

    private func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: source + "/" + name)) }

    @MainActor private func wait(_ what: String, until done: () -> Bool) {
        let end = Date() + 20
        while !done() && Date() < end { RunLoop.main.run(until: Date() + 0.02) }
        XCTAssertTrue(done(), what)
    }

    @MainActor private func makeBackup() throws -> BackupModel {
        let home = Home(path: root + "/home")
        let config = BackupConfig(name: "Test", destination: root + "/share/Test.turnbacktime", sources: [source])
        _ = try Repository.create(config, password: "secret", home: home, iterations: 1000)
        let model = try BackupModel(name: "Test", home: home)
        for text in ["one", "second", "the third"] {
            try write("folder/file.txt", text)
            if text == "second" { try FileManager.default.removeItem(atPath: source + "/folder/gone.txt") } else { try write("folder/gone.txt", text) }
            model.backUp()
            wait("backup") { !model.isBusy }
            XCTAssertNil(model.message?.text)
        }
        try FileManager.default.removeItem(atPath: source + "/folder/gone.txt")
        model.backUp()
        wait("backup") { !model.isBusy }
        return model
    }

    @MainActor private func tree(_ model: BackupModel, moment: Moment = .everything, search: String = "", opened: @escaping (RecoveryNode) -> Void = { _ in }) -> (NSOutlineView, RecoveryTree.Coordinator) {
        let view = RecoveryTree(backup: model, moment: moment, search: search, generation: 0, selected: .constant([]), showVersions: opened)
        let c = view.makeCoordinator()
        let outline = NSOutlineView()
        let column = NSTableColumn(identifier: .init("name"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = c
        outline.delegate = c
        c.tree = outline
        c.reload()
        return (outline, c)
    }

    @MainActor private func node(_ outline: NSOutlineView, _ name: String) -> RecoveryNode? {
        for _ in 0..<3 { for r in 0..<outline.numberOfRows { outline.expandItem(outline.item(atRow: r)) } }
        return (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? RecoveryNode }.first { $0.item.name == name }
    }

    @MainActor private func choose(_ menu: NSMenu, _ title: String) throws {
        let i = menu.indexOfItem(withTitle: title)
        XCTAssertGreaterThanOrEqual(i, 0, title)
        menu.performActionForItem(at: i)
    }

    @MainActor func testRightClickShowsVersionsAndRestoresThem() throws {
        let model = try makeBackup()
        var opened: String?
        let (outline, c) = tree(model, opened: { opened = $0.path })
        let file = try XCTUnwrap(node(outline, "file.txt"))
        let menu = NSMenu()
        menu.autoenablesItems = false
        c.fill(menu, for: file)
        XCTAssertEqual(menu.items.first?.title, "3 Versions")
        let versions = menu.items.filter { $0.submenu != nil }
        XCTAssertEqual(versions.count, 3)
        XCTAssertTrue(versions[0].title.hasSuffix("9 bytes  –  current"), versions[0].title)
        XCTAssertTrue(versions[2].title.hasSuffix("3 bytes"), versions[2].title)
        XCTAssertEqual(versions[2].submenu?.items.map(\.title), ["Recover", "Recover To…", "Open a Copy"])

        // Put the first version back. The file is out of the way, so nothing needs to be asked.
        try FileManager.default.removeItem(atPath: file.path)
        try choose(versions[2].submenu!, "Recover")
        wait("restored") { model.message != nil }
        XCTAssertEqual(model.message?.title, "Restore finished")
        XCTAssertEqual(try String(contentsOfFile: file.path, encoding: .utf8), "one")

        try choose(menu, "Show All Versions…")
        wait("opened") { opened == file.path }
    }

    @MainActor func testDeletedFilesAndFolders() throws {
        let model = try makeBackup()
        let (outline, c) = tree(model)
        let gone = try XCTUnwrap(node(outline, "gone.txt"))
        XCTAssertTrue(gone.item.isDeleted)
        let menu = NSMenu()
        c.fill(menu, for: gone)
        XCTAssertEqual(menu.items.first?.title, "2 Versions")
        XCTAssertTrue(menu.items[1].title.hasSuffix("deleted"))
        c.fill(menu, for: try XCTUnwrap(node(outline, "folder")))
        let folderMenu = NSMenu()
        c.fill(folderMenu, for: try XCTUnwrap(node(outline, "folder")))
        XCTAssertEqual(folderMenu.items.map(\.title), ["Recover Folder", "Recover Folder To…"])

        let now = tree(model, moment: .run(4)).0
        XCTAssertNil(node(now, "gone.txt"))
        let (found, _) = tree(model, search: "gone")
        XCTAssertEqual((0..<found.numberOfRows).compactMap { (found.item(atRow: $0) as? RecoveryNode)?.path }, [source + "/folder/gone.txt"])
    }

    @MainActor func testFinderServices() throws {
        let model = try makeBackup(), app = AppModel(home: model.home)
        let backup = try XCTUnwrap(app.selected)
        let delegate = AppDelegate()
        func choose(_ selector: Selector, _ paths: [String]) {
            let board = NSPasteboard.withUniqueName()
            board.writeObjects(paths.map { NSURL(fileURLWithPath: $0) })
            var error: NSString = ""
            withUnsafeMutablePointer(to: &error) { p in
                if selector == #selector(AppDelegate.restoreFiles) { delegate.restoreFiles(board, userData: "", error: .init(p)) } else { delegate.backUpFiles(board, userData: "", error: .init(p)) }
            }
            XCTAssertEqual(error, "")
            RunLoop.main.run(until: Date() + 0.1)
        }

        // One file opens its versions, also when Finder is what started the app.
        choose(#selector(AppDelegate.restoreFiles), [source + "/folder/file.txt"])
        XCTAssertNil(backup.showing)
        delegate.model = app
        wait("shown") { backup.showing != nil }
        XCTAssertEqual(backup.showing?.path, source + "/folder/file.txt")
        XCTAssertEqual(backup.reveal, [source + "/folder/file.txt"])

        // A folder is selected in the tree and opened, so that deleted files in it are in view.
        choose(#selector(AppDelegate.restoreFiles), [source + "/folder"])
        XCTAssertNil(backup.showing)
        let (outline, c) = tree(backup)
        c.reveal(backup.reveal)
        XCTAssertEqual((outline.item(atRow: outline.selectedRow) as? RecoveryNode)?.path, source + "/folder")
        XCTAssertEqual((outline.item(atRow: outline.selectedRow + 1) as? RecoveryNode)?.path, source + "/folder/file.txt")
        c.reveal([source + "/folder/file.txt", source + "/folder/gone.txt", source + "/not there"])
        XCTAssertEqual(outline.selectedRowIndexes.count, 2)

        // A new file isn't there yet. After "Back Up Now" it is.
        try write("folder/new.txt", "new")
        choose(#selector(AppDelegate.restoreFiles), [source + "/folder/new.txt"])
        XCTAssertEqual(app.message?.title, "“new.txt” isn't in a backup yet")
        XCTAssertTrue(app.message!.text.contains("The next backup of “Test” includes it"), app.message!.text)
        app.message = nil
        choose(#selector(AppDelegate.backUpFiles), [source + "/folder/new.txt"])
        wait("backed up") { !backup.isBusy && backup.repo.entry(for: self.source + "/folder/new.txt") != nil }
        XCTAssertNil(app.message?.text)

        // What a backup leaves out, or doesn't know, is said and not ignored.
        let runs = backup.runs.count
        try write(".DS_Store", "x")
        choose(#selector(AppDelegate.backUpFiles), [source + "/.DS_Store", root + "/share"])
        XCTAssertEqual(app.message?.title, "2 items aren't backed up")
        XCTAssertTrue(app.message!.text.contains("matches one of the exclusions"), app.message!.text)
        XCTAssertTrue(app.message!.text.contains("None of the backups"), app.message!.text)
        XCTAssertFalse(backup.isBusy)
        XCTAssertEqual(backup.runs.count, runs)
    }

    @MainActor func testShortcutShowsHiddenFolders() throws {
        let defaults = UserDefaults.standard, key = "showHiddenFolders", before = defaults.object(forKey: key)
        defer { defaults.set(before, forKey: key) }
        defaults.set(false, forKey: key)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: FolderPicker(selection: .constant(FolderSelection()), followLinks: .constant(false)))
        window.orderBack(nil)
        RunLoop.main.run(until: Date() + 0.3)
        func press(_ flags: NSEvent.ModifierFlags, _ typed: String) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                       context: nil, characters: typed, charactersIgnoringModifiers: typed, isARepeat: false, keyCode: 47))
            NSApplication.shared.postEvent(event, atStart: true)
            while let next = NSApp.nextEvent(matching: .any, until: Date() + 0.1, inMode: .default, dequeue: true) { NSApp.sendEvent(next) }
        }
        try press([.command, .shift], ">")
        XCTAssertTrue(defaults.bool(forKey: key))
        try press(.command, ".")
        XCTAssertTrue(defaults.bool(forKey: key), "Command-Period is something else")
        try press([.command, .shift], ">")
        XCTAssertFalse(defaults.bool(forKey: key))
        window.contentView = nil
        window.close()
    }

    @MainActor func testRemovingABackup() throws {
        let share = root + "/share/Test.turnbacktime"
        var backup = try makeBackup()
        let app = AppModel(home: backup.home)
        XCTAssertEqual(app.selection, "Test")
        backup = try XCTUnwrap(app.selected)
        app.remove(backup, deletingData: false)
        wait("removed") { app.backups.isEmpty }
        XCTAssertNil(app.selection)
        XCTAssertTrue(FileManager.default.fileExists(atPath: share + "/repository.json"))

        _ = try Repository.connect(to: share, home: backup.home)
        app.reload(select: "Test")
        app.remove(try XCTUnwrap(app.selected), deletingData: true)
        wait("deleted") { app.backups.isEmpty }
        XCTAssertFalse(FileManager.default.fileExists(atPath: share))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source + "/folder/file.txt"))
        XCTAssertNil(app.message?.text)
    }

    @MainActor func testFailuresAreShown() throws {
        let model = try makeBackup()
        var config = model.config
        config.offline = false
        try model.save(config)
        rename(root + "/share", root + "/unplugged")
        model.backUp()
        wait("failed") { model.message != nil }
        XCTAssertEqual(model.activity.first?.error == nil, false)
        XCTAssertNotNil(model.lastSuccess)
        // Browsing still works without the share.
        XCTAssertNotNil(node(tree(model).0, "file.txt"))
    }

    @MainActor func testWithoutTheDrive() throws {
        let model = try makeBackup()
        rename(root + "/share", root + "/unplugged")
        try write("folder/file.txt", "without the drive")
        model.backUp()
        wait("backup") { !model.isBusy }
        XCTAssertNil(model.message?.text)
        XCTAssertEqual(model.lastSuccess?.offline, true)
        XCTAssertGreaterThan(model.summary?.waiting ?? 0, 0)
        model.checkDrive()
        XCTAssertNil(model.isAway)
        wait("looked") { model.isAway != nil }
        XCTAssertEqual(model.isAway, true)
        let versions = try model.repo.versions(of: source + "/folder/file.txt")
        XCTAssertEqual(versions.map(\.isOnThisMac), [true, false, false, false])
        XCTAssertEqual(VersionsSheet.explain(versions), "The backup drive isn't connected. 1 version can be recovered now. 3 more are on the drive.")
        XCTAssertEqual(VersionsSheet.explain(Array(versions[1...])), "The backup drive isn't connected. All 3 versions are on the drive.")
        let menu = NSMenu(), (outline, c) = tree(model)
        c.fill(menu, for: try XCTUnwrap(node(outline, "file.txt")))
        let titles = menu.items.filter { $0.submenu != nil }.map(\.title)
        XCTAssertTrue(titles[0].hasSuffix("current  –  on this Mac"), titles[0])
        XCTAssertTrue(titles[1].hasSuffix("on the drive, not connected"), titles[1])
        try FileManager.default.removeItem(atPath: source + "/folder/file.txt")
        model.restore([.init(path: source + "/folder/file.txt", selection: .version(versions[0].id))], elsewhere: false)
        wait("restored") { model.message != nil }
        XCTAssertEqual(try String(contentsOfFile: source + "/folder/file.txt", encoding: .utf8), "without the drive")

        rename(root + "/unplugged", root + "/share")
        model.checkDrive()
        wait("looked") { model.isAway == false }
        model.backUp()
        wait("backup") { !model.isBusy }
        XCTAssertEqual(model.summary?.waiting, 0)
        XCTAssertNil(model.lastSuccess?.offline)
    }

    /// Adds a second computer to the backup, with the same large file and one of its own.
    @MainActor private func addAnother(to model: BackupModel) throws -> (home: Home, source: String) {
        let home = Home(path: root + "/Studio Mac"), files = root + "/studio"
        try FileManager.default.createDirectory(atPath: files, withIntermediateDirectories: true)
        try Data("only there".utf8).write(to: URL(fileURLWithPath: files + "/theirs.txt"))
        let repo = try Repository.connect(to: model.config.destination, password: "secret", as: .new(sources: [files]), home: home)
        _ = try Backup.run(repo)
        model.backUp()
        wait("backup") { !model.isBusy }
        return (home, files)
    }

    @MainActor func testAnotherComputer() throws {
        let model = try makeBackup()
        let files = try XCTUnwrap(model.summary).files
        XCTAssertEqual(model.others, [])
        let other = try addAnother(to: model)
        XCTAssertNil(model.message?.text)
        XCTAssertEqual(model.others.map(\.name), ["Studio Mac"])
        XCTAssertEqual(model.summary?.files, files, "the counts are about this Mac")

        XCTAssertNil(node(tree(model).0, "theirs.txt"))
        model.viewing = model.others[0].id
        XCTAssertEqual(model.browsedRuns.count, 1)
        let (outline, c) = tree(model)
        XCTAssertNil(node(outline, "file.txt"))
        let theirs = try XCTUnwrap(node(outline, "theirs.txt"))
        XCTAssertEqual(theirs.path, other.source + "/theirs.txt")
        let menu = NSMenu()
        c.fill(menu, for: theirs)
        let version = try XCTUnwrap(menu.items.first { $0.submenu != nil }?.submenu)
        XCTAssertEqual(version.items.map(\.title), ["Recover To…", "Open a Copy"], "never over a file of this Mac")

        // It leaves, and this Mac finds out at its next backup.
        let app = AppModel(home: other.home)
        app.remove(try XCTUnwrap(app.selected), deletingData: true)
        wait("left") { app.backups.isEmpty }
        XCTAssertNil(app.message?.text)
        model.backUp()
        wait("backup") { !model.isBusy }
        XCTAssertEqual(model.others, [])
        XCTAssertNil(model.viewing)
        XCTAssertNotNil(node(tree(model).0, "file.txt"))
    }

    /// The bar at the bottom changes all the time then, and starts with next to nothing to say.
    @MainActor func testWindowDuringABackup() throws {
        let model = try makeBackup()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BackupView(backup: model).environmentObject(AppModel(home: model.home)))
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        for i in 0..<5 {
            try write("folder/large \(i)", String(repeating: "line \(i)\n", count: 300_000))
            model.backUp()
            XCTAssertTrue(model.isBusy)
            wait("backup") {
                window.contentView?.layoutSubtreeIfNeeded()
                window.contentView?.display()
                return !model.isBusy
            }
        }
        for texts in [["a", "a"], ["a"], []] {
            let view = NSHostingView(rootView: FittingText(texts: texts).frame(width: 100))
            view.layoutSubtreeIfNeeded()
        }
    }

    func testCompressedSize() {
        XCTAssertEqual(Format.compressed(1_414_860_909, to: 1_278_471_111), "\(Format.size(1_278_471_111)) (−10%)")
        XCTAssertEqual(Format.compressed(1_000_000_000, to: 1000), "\(Format.size(1000)) (−99%)")
        for (read, stored) in [(0, 0), (0, 300), (6, 98), (1000, 1000), (1000, 999)] as [(Int64, Int64)] {
            XCTAssertEqual(Format.compressed(read, to: stored), Format.size(stored))
        }

        var r = BackupReport()
        (r.newFiles, r.unchangedFiles) = (3, 550)
        XCTAssertEqual(Format.progress(r), ["553 files checked"])
        (r.bytesRead, r.bytesStored) = (6, 98)
        XCTAssertEqual(Format.progress(r), ["553 files checked", "6 bytes read, 98 bytes stored"])
        (r.bytesRead, r.bytesStored) = (1_414_860_909, 1_278_471_111)
        XCTAssertEqual(Format.progress(r), ["553 files checked", "\(Format.size(1_414_860_909)) compressed to \(Format.size(1_278_471_111)) (−10%)"])
    }

    @MainActor func testUpdatesWaitForBackups() {
        let updater = Updater()
        var isBusy = true, installed = 0
        updater.isBusy = { isBusy }
        XCTAssertTrue(updater.postpone(every: 0.05) { installed += 1 })
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(installed, 0)
        isBusy = false
        wait("installed") { installed > 0 }
        RunLoop.main.run(until: Date() + 0.2)
        XCTAssertEqual(installed, 1)
        XCTAssertFalse(updater.postpone { XCTFail("Sparkle does it itself then") })
    }

    /// Not a check: draws the windows to look at. Set TURNBACK_SNAPSHOTS to a folder.
    @MainActor func testSnapshots() throws {
        guard let folder = ProcessInfo.processInfo.environment["TURNBACK_SNAPSHOTS"] else { throw XCTSkip("Only when asked") }
        let model = try makeBackup()
        let app = AppModel(home: model.home)
        func draw(_ name: String, _ view: some View) throws {
            let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 100, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: view.environmentObject(app).background(Color(nsColor: .windowBackgroundColor)))
            window.contentView = host
            window.setContentSize(host.fittingSize)
            window.orderBack(nil)
            RunLoop.main.run(until: Date() + 0.7)
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: folder + "/\(name).png"))
            window.close()
        }
        try draw("add", AddBackupSheet())
        try draw("network", NetworkSheet { _ in })
        let share = NetworkShare(host: "nas", share: "storage", user: "lars", path: "turnbacktime")
        try draw("network-missing", NetworkSheet(done: { _ in }, address: "nas/storage/turnbacktime", missing: NetworkLogin(share: share, password: "", tested: true, point: "")))
        try draw("network-problem", NetworkSheet(done: { _ in }, address: "nas/storage/turnbacktime",
                                                 problem: "This Mac is already connected to nas/storage as “lars”. Use that user name, or eject it in Finder first"))
        try draw("updates", UpdateSettings())
        var run = RunInfo(id: 1, started: Date() - 16, finished: Date(), complete: true)
        (run.newFiles, run.bytesRead, run.bytesStored, run.totalBytes) = (123_553, 141_486_090_900, 127_847_111_100, 141_486_090_900)
        var report = BackupReport()
        (report.newFiles, report.bytesRead, report.bytesStored) = (123_553, run.bytesRead, run.bytesStored)
        let parts = Format.progress(report) + ["1h 6m 40s"]
        let texts = ["Backing up: " + parts.joined(separator: ", "), "Backing up: " + parts.suffix(2).joined(separator: ", ")]
        for width in [620, 500, 400] as [CGFloat] { try draw("progress-\(Int(width))", FittingText(texts: texts).padding(8).frame(width: width)) }
        try draw("activity-large", ActivityCard(activity: Activity(started: Date() - 4000, finished: Date(), run: run)).padding(20).frame(width: 800))
        _ = try Repository.create(BackupConfig(name: "Empty", destination: root + "/share/Empty.turnbacktime", sources: [source]), password: nil, home: model.home)
        let empty = try BackupModel(name: "Empty", home: model.home)
        let saved = UserDefaults.standard.string(forKey: "tab")
        defer { UserDefaults.standard.set(saved, forKey: "tab") }
        for tab in BackupView.Tab.allCases {
            UserDefaults.standard.set(tab.rawValue, forKey: "tab")
            try draw("empty-\(tab)", BackupView(backup: empty).frame(width: 800, height: 560))
            try draw("full-\(tab)", BackupView(backup: model).frame(width: 800, height: 560))
        }
        try draw("versions", VersionsSheet(backup: model, path: source + "/folder/file.txt"))
        try draw("settings-exclusions-before", SettingsSheet(backup: model, page: .exclusions))
        var filled = model.config
        filled.exclude = DeveloperFolders.adding(to: filled.exclude)
        filled.schedule = Schedule()
        filled.schedule?.kind = .weekly
        filled.schedule?.weekdays = [2, 4, 6]
        try model.save(filled)
        UserDefaults.standard.set("Backup", forKey: "tab")
        try draw("scheduled", BackupView(backup: model).frame(width: 800, height: 700))
        for p in SettingsSheet.Page.allCases { try draw("settings-\(p)", SettingsSheet(backup: model, page: p)) }

        _ = try addAnother(to: model)
        for tab in ["Backup", "Recovery"] {
            UserDefaults.standard.set(tab, forKey: "tab")
            model.viewing = tab == "Recovery" ? model.others[0].id : nil
            try draw("shared-\(tab)", BackupView(backup: model).frame(width: 800, height: 700))
        }
        model.viewing = nil
        try draw("connect", ConnectSheet(path: model.config.destination, computers: try model.repo.computers()))

        rename(root + "/share", root + "/unplugged")
        for text in ["without the drive", "still without the drive"] {
            try write("folder/file.txt", text)
            model.backUp()
            wait("backup") { !model.isBusy }
        }
        model.checkDrive()
        wait("looked") { model.isAway != nil }
        try draw("offline-versions", VersionsSheet(backup: model, path: source + "/folder/file.txt"))
        for tab in ["Backup", "Activity"] {
            UserDefaults.standard.set(tab, forKey: "tab")
            try draw("offline-\(tab)", BackupView(backup: model).frame(width: 800, height: 800))
        }
    }
}
