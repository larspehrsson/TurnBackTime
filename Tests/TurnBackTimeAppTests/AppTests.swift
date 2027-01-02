import SwiftUI
import XCTest
@testable import TurnBackTimeApp
@testable import TurnBackTimeCore

final class AppTests: XCTestCase {
    private var root = ""
    private var source: String { root + "/source" }

    override func setUpWithError() throws {
        LockedKey.allowWeakForTests = true
        Repository.diskForTests = (500_000_000_000, 1_000_000_000_000)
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
        XCTAssertEqual(versions[2].submenu?.items.map(\.title), ["Recover", "Recover To…", "Open a Copy", "Compare with Current File"])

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
        // The last backup found that it was gone.
        let found = try XCTUnwrap(model.runs.first).finished
        XCTAssertEqual(gone.item.deleted, found)
        XCTAssertTrue(menu.items[1].title.hasSuffix("  –  deleted " + Format.dateInText(found)), menu.items[1].title)
        func cell(_ n: RecoveryNode) -> NSTableCellView? { c.outlineView(outline, viewFor: NSTableColumn(identifier: .init("name")), item: n) as? NSTableCellView }
        XCTAssertEqual(cell(gone)?.textField?.stringValue, "gone.txt (deleted today)")
        XCTAssertEqual(cell(gone)?.toolTip, gone.path + "\nGone since the backup of " + Format.dateInText(found))
        XCTAssertEqual(cell(try XCTUnwrap(node(outline, "file.txt")))?.textField?.stringValue, "file.txt")
        XCTAssertFalse(Format.dayInText(found - 40 * 86400).contains(":"), "only the day")
        c.fill(menu, for: try XCTUnwrap(node(outline, "folder")))
        let folderMenu = NSMenu()
        c.fill(folderMenu, for: try XCTUnwrap(node(outline, "folder")))
        XCTAssertEqual(folderMenu.items.map(\.title), ["Recover Folder", "Recover Folder To…", "", "Exclude from Backup"])

        let now = tree(model, moment: .run(4)).0
        XCTAssertNil(node(now, "gone.txt"))
        // What is still on this Mac would only be backed up again.
        c.fill(menu, for: gone)
        XCTAssertEqual(menu.items.last?.title, "Delete from Backup…")
        c.fill(menu, for: try XCTUnwrap(node(outline, "file.txt")))
        XCTAssertEqual(menu.items.last?.title, "Exclude from Backup")
        let (then, d) = tree(model, moment: .run(1))
        d.fill(menu, for: try XCTUnwrap(node(then, "gone.txt")))
        XCTAssertEqual(menu.items.last?.title, "Show All Versions…", "in an earlier backup it isn't deleted")
        let (hits, _) = tree(model, search: "gone")
        XCTAssertEqual((0..<hits.numberOfRows).compactMap { (hits.item(atRow: $0) as? RecoveryNode)?.path }, [source + "/folder/gone.txt"])
    }

    @MainActor func testExcludeFromRecoveryMenu() throws {
        let model = try makeBackup()
        let (outline, c) = tree(model)
        let file = try XCTUnwrap(node(outline, "file.txt"))
        let folder = try XCTUnwrap(node(outline, "folder"))
        let sourceNode = try XCTUnwrap(node(outline, (source as NSString).lastPathComponent))
        let menu = NSMenu()
        menu.autoenablesItems = false

        // A file or subfolder inside a source can be excluded; a source itself cannot.
        c.fill(menu, for: sourceNode)
        XCTAssertEqual(menu.items.map(\.title), ["Recover Folder", "Recover Folder To…"])
        XCTAssertTrue(model.canExclude(folder.path, isFolder: true))
        let patterns = model.config.exclude

        menu.removeAllItems()
        c.fill(menu, for: file)
        XCTAssertEqual(menu.items.last?.title, "Exclude from Backup")
        try choose(menu, "Exclude from Backup")
        wait("excluded") { model.config.excludedPaths == [file.path] }
        XCTAssertEqual(model.config.exclude, patterns, "a pattern would also count for the other sources")

        // Once excluded, the option is no longer shown, and the next backup stops tracking it.
        XCTAssertFalse(model.canExclude(file.path, isFolder: false))
        menu.removeAllItems()
        c.fill(menu, for: file)
        XCTAssertEqual(menu.items.last?.title, "Show All Versions…")

        try write("folder/file.txt", "ignored change")
        model.backUp()
        wait("backup") { !model.isBusy }
        let versions = try model.repo.versions(of: file.path)
        XCTAssertEqual(versions.count, 3)
        XCTAssertFalse(versions[0].isCurrent)
    }

    @MainActor func testFolderSizes() throws {
        let model = try makeBackup()
        try FileManager.default.createDirectory(atPath: source + "/big", withIntermediateDirectories: true)
        try write("big/file", String(repeating: "x", count: 1000))
        model.backUp()
        wait("backup") { !model.isBusy }
        let (outline, c) = tree(model)
        XCTAssertNil(node(outline, "big")?.size, "not waited for")
        let selected = outline.row(forItem: node(outline, "big"))
        outline.selectRowIndexes([selected], byExtendingSelection: false)
        let rows = outline.numberOfRows
        wait("sizes") { self.node(outline, "big")?.size == 1000 }
        XCTAssertEqual(node(outline, "folder")?.size, 9, "without the deleted file")
        XCTAssertEqual(node(outline, "source")?.size, 1009)
        XCTAssertEqual(outline.numberOfRows, rows, "what was open stays open")
        XCTAssertEqual(outline.selectedRow, selected)
        // The next time they are there at once.
        XCTAssertEqual(node(tree(model).0, "big")?.size, 1000)
        XCTAssertEqual(tree(model, search: "big").0.numberOfRows, 1)
        // The biggest first, when they come after the sorting.
        let order = { (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? RecoveryNode)?.item.name }.filter { ["big", "folder"].contains($0) } }
        outline.sortDescriptors = [NSSortDescriptor(key: "size", ascending: true)]
        _ = node(outline, "big")
        XCTAssertEqual(order(), ["folder", "big"])
        try write("folder/file.txt", String(repeating: "y", count: 5000))
        model.backUp()
        wait("backup") { !model.isBusy }
        c.reload()
        wait("new sizes") { self.node(outline, "folder")?.size == 5000 }
        XCTAssertEqual(order(), ["big", "folder"])
    }

    @MainActor func testSizesInTheFolderPicker() throws {
        let home = root + "/me"
        func add(_ name: String, _ size: Int) throws {
            try FileManager.default.createDirectory(atPath: ((home + "/" + name) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(count: size).write(to: URL(fileURLWithPath: home + "/" + name))
        }
        try add("file", 1)
        try add("code/a/b/c/d/e/file", 20)
        try add("code/skipped/x", 9)
        try add("Documents/letter", 300)
        try add("Downloads/big/movie", 4000)
        try add("Library/Containers/app/data", 50_000)
        try add("Library/Caches/x", 600_000)
        try add("Pictures/My.photoslibrary/one", 7_000_000)
        try add("Pictures/loose", 80_000_000 / 1000)
        var config = BackupConfig(name: "x", destination: "/x", sources: [home + "/Documents"])
        config.exclude = ["skipped/"]
        let sizes = FolderSizes(.init(config), home: home, seesEverything: false)
        func size(_ path: String) -> DiskSizes.Size? { sizes.size(of: path.isEmpty ? home : home + "/" + path) }
        XCTAssertNil(size(""))
        sizes.look(at: home, isOpen: true)
        wait("home") { size("") != nil }
        XCTAssertEqual(size("code"), .init(bytes: 20))
        XCTAssertEqual(size("code/a/b/c"), .init(bytes: 20))
        XCTAssertNil(size("code/a/b/c/d"), "only when someone looks")
        XCTAssertEqual(size("code/skipped"), .init(isExcluded: true))
        XCTAssertEqual(size("code/skipped/in/it"), .init(isExcluded: true))
        XCTAssertEqual(size("Documents"), .init(bytes: 300), "in the backup already")
        XCTAssertEqual(size("Downloads"), .init(isComplete: false), "macOS would ask")
        XCTAssertEqual(size("Library"), .init(bytes: 600_000, isComplete: false))
        XCTAssertEqual(size("Pictures"), .init(bytes: 80_000, isComplete: false))
        XCTAssertEqual(size(""), .init(bytes: 1 + 20 + 300 + 600_000 + 80_000, isComplete: false))
        sizes.look(at: home + "/code/a/b/c/d")
        sizes.look(at: home + "/Downloads", isOpen: true)
        sizes.look(at: home + "/Library", isOpen: true)
        wait("opened") { size("code/a/b/c/d") != nil && size("Downloads") == .init(bytes: 4000) && size("Library") != nil }
        XCTAssertEqual(size("Library"), .init(bytes: 600_000, isComplete: false), "what is in it still isn't opened")
        // Stopped halfway, it goes on the next time.
        let again = FolderSizes(.init(config), home: home, seesEverything: true)
        again.look(at: home)
        again.stop()
        again.look(at: home)
        wait("everything") { again.size(of: home) == .init(bytes: 1 + 20 + 300 + 4000 + 650_000 + 7_080_000) }
    }

    @MainActor func testCopiesThatWereOpened() throws {
        let old = root + "/copies/" + UUID().uuidString, new = root + "/copies/" + UUID().uuidString, other = root + "/copies/other"
        for f in [old, new, other] { try FileManager.default.createDirectory(atPath: f, withIntermediateDirectories: true) }
        for f in [old, other] { try FileManager.default.setAttributes([.creationDate: Date() - 2 * 86400], ofItemAtPath: f) }
        BackupModel.removeOldCopies(in: root + "/copies")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root + "/copies").count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old))
        try write("tool", "#!/bin/sh")
        BackupModel.quarantine(source + "/tool")
        XCTAssertGreaterThan(getxattr(source + "/tool", "com.apple.quarantine", nil, 0, 0, 0), 20)
    }

    func testCompareTools() throws {
        func app(_ name: String, _ id: String, _ program: String) throws -> URL {
            let url = URL(fileURLWithPath: root + "/apps/\(name).app"), file = url.path + "/Contents/" + program
            try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: file, contents: Data("#!/bin/sh".utf8), attributes: [.posixPermissions: 0o755])
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id, "CFBundleExecutable": name], format: .xml, options: 0).write(to: url.appendingPathComponent("Contents/Info.plist"))
            return url
        }
        let merge = try app("FileMerge", "com.apple.FileMerge", "MacOS/FileMerge"), beyond = try app("Beyond Compare", "com.ScooterSoftware.BeyondCompare", "MacOS/bcomp")
        let unknown = try app("Differ", "com.example.differ", "MacOS/Differ")
        let installed = CompareTool.installed { ["com.apple.FileMerge": merge, "com.ScooterSoftware.BeyondCompare": beyond][$0] }
        XCTAssertEqual(installed.map(\.name), ["Beyond Compare", "FileMerge"])
        XCTAssertEqual(installed[0].command("/old", "/new"), ["/old", "/new"])
        XCTAssertEqual(installed[1].command("/old", "/new"), ["-left", "/old", "-right", "/new"])
        XCTAssertEqual(CompareTool.current("", among: installed)?.name, "Beyond Compare")
        XCTAssertEqual(CompareTool.current("com.apple.FileMerge", among: installed)?.name, "FileMerge")
        XCTAssertEqual(CompareTool.current("com.gone", among: installed)?.name, "Beyond Compare")
        let other = try XCTUnwrap(CompareTool.current(unknown.path, among: installed))
        XCTAssertEqual([other.id, other.name, other.app?.path, other.program], [unknown.path, "Differ", unknown.path, nil])
        XCTAssertEqual(CompareTool.at(merge.path)?.program, installed[1].program, "known, wherever it is")
        XCTAssertNil(CompareTool.at(root + "/nothing"))
        try write("text", "no program")
        XCTAssertNil(CompareTool.at(source + "/text"))
        XCTAssertNil(CompareTool.current("", among: []))
    }

    @MainActor func testCompareWithCurrentFile() throws {
        let model = try makeBackup(), path = source + "/folder/file.txt", seen = root + "/seen"
        func tool(_ script: String) throws -> CompareTool {
            FileManager.default.createFile(atPath: root + "/tool", contents: Data("#!/bin/sh\n\(script)\n".utf8), attributes: [.posixPermissions: 0o755])
            return try XCTUnwrap(.at(root + "/tool"))
        }
        try write("folder/file.txt", "on this Mac now")
        let old = try XCTUnwrap(model.repo.versions(of: path).last)
        XCTAssertTrue(model.canCompare(path))
        model.compare(path, version: old, with: try tool("{ cat \"$1\"; echo; cat \"$2\"; echo; echo \"$1\"; echo \"$2\"; } > '\(seen).new'; mv '\(seen).new' '\(seen)'; exit 1"))
        wait("compared") { FileManager.default.fileExists(atPath: seen) }
        let lines = try String(contentsOfFile: seen, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(Array(lines[0...1]), ["one", "on this Mac now"])
        XCTAssertTrue(lines[2].hasSuffix("/Backup of \(BackupModel.stamp(old.backedUp))/file.txt"), lines[2])
        XCTAssertEqual(lines[3], path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "on this Mac now")
        wait("done") { !model.isBusy }
        XCTAssertNil(model.message)
        model.compare(path, version: old, with: try tool("exit 3"))
        wait("problem") { model.message?.text == "tool stopped with error 3." }
        model.message = nil
        model.compare(path, version: old, with: nil)
        XCTAssertEqual(model.message?.title, "No program to compare files with")

        // In the menu, only when there is something to compare with.
        func titles() -> [String] {
            let (outline, c) = tree(model), menu = NSMenu()
            c.fill(menu, for: node(outline, "file.txt")!)
            return menu.items.compactMap(\.submenu).first?.items.map(\.title) ?? []
        }
        XCTAssertEqual(titles().last, "Compare with Current File")
        try FileManager.default.removeItem(atPath: path)
        XCTAssertFalse(model.canCompare(path))
        XCTAssertEqual(titles().last, "Open a Copy")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        XCTAssertFalse(model.canCompare(path))
    }

    @MainActor func testRecoveryKeepsItsPlace() throws {
        let model = try makeBackup(), saved = UserDefaults.standard.string(forKey: "tab"), seen = root + "/seen"
        for i in 100..<300 { try write("folder/\(i).txt", "\(i)") }
        model.backUp()
        wait("backup") { !model.isBusy }
        UserDefaults.standard.set("Recovery", forKey: "tab")
        defer { UserDefaults.standard.set(saved, forKey: "tab") }
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 800, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BackupView(backup: model).environmentObject(AppModel(home: model.home)))
        window.orderBack(nil)
        defer { window.close() }
        func find(_ view: NSView?) -> NSOutlineView? { view as? NSOutlineView ?? view?.subviews.lazy.compactMap(find).first }
        wait("tree") { find(window.contentView)?.numberOfRows ?? 0 > 0 }
        let outline = try XCTUnwrap(find(window.contentView))
        _ = node(outline, "file.txt")
        func path(_ row: Int) -> String { (outline.item(atRow: row) as? RecoveryNode)?.path ?? "none" }
        func row(_ name: String) throws -> Int { try XCTUnwrap((0..<outline.numberOfRows).first { path($0) == source + "/folder/" + name }) }
        outline.scrollRowToVisible(try row("250.txt"))
        outline.selectRowIndexes([try row("248.txt")], byExtendingSelection: false)
        RunLoop.main.run(until: Date() + 0.2)
        func place() -> [String] { [path(outline.rows(in: outline.visibleRect).location), path(outline.selectedRow)] }
        let before = place()
        XCTAssertEqual(before[1], source + "/folder/248.txt")
        XCTAssertNotEqual(before[0], path(0))

        // Comparing, also from the window with all versions, which stays open.
        FileManager.default.createFile(atPath: root + "/tool", contents: Data("#!/bin/sh\ntouch '\(seen)'\n".utf8), attributes: [.posixPermissions: 0o755])
        let version = try XCTUnwrap(model.repo.versions(of: before[1]).first), hasSheets = Self.isLoggedIn
        if hasSheets {
            model.showing = .init(path: before[1])
            wait("versions") { window.attachedSheet != nil }
        }
        let sheet = window.attachedSheet
        model.compare(before[1], version: version, with: .at(root + "/tool"))
        wait("compared") { FileManager.default.fileExists(atPath: seen) && !model.isBusy }
        RunLoop.main.run(until: Date() + 0.3)
        XCTAssertEqual(place(), before)
        XCTAssertTrue(window.attachedSheet === sheet)
        if hasSheets {
            var shown: [String] = []
            let watch = model.$message.sink { if let m = $0 { shown.append(m.title + (window.attachedSheet == nil ? ", alone" : ", behind")) } }
            model.compare(before[1], version: version, with: nil)
            wait("a problem is shown when the window is gone") { shown.last == "No program to compare files with, alone" }
            withExtendedLifetime(watch) {}
            XCTAssertNil(model.showing)
        }

        // A backup that adds rows above it.
        for i in 0..<30 { try write("folder/0 \(i).txt", "new") }
        model.backUp()
        wait("backup") { !model.isBusy }
        RunLoop.main.run(until: Date() + 0.5)
        XCTAssertNoThrow(try row("0 7.txt"))
        XCTAssertEqual(place(), before)
    }

    /// Going through the backups keeps the selected file, or the folder that it was in.
    @MainActor func testSelectionFollowsTheMoment() throws {
        let model = try makeBackup(), folder = source + "/folder"
        for i in 100..<300 { try write("folder/\(i).txt", "\(i)") }
        model.backUp()
        wait("backup") { !model.isBusy }
        let (outline, c) = tree(model)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        scroll.documentView = outline
        func selected() -> [String] {
            RunLoop.main.run(until: Date() + 0.05)
            return outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? RecoveryNode)?.path }
        }
        func select(_ names: String...) throws { outline.selectRowIndexes(IndexSet(try names.map { outline.row(forItem: try XCTUnwrap(node(outline, $0))) }), byExtendingSelection: false) }
        func show(_ moment: Moment) -> [String] { c.parent.moment = moment; c.follow(); return selected() }
        func isInView() -> Bool { outline.rows(in: outline.visibleRect).contains(outline.selectedRow) }

        // It was deleted before the second backup, was back in the third one, and is deleted now.
        try select("gone.txt")
        XCTAssertEqual(show(.run(4)), [folder])
        XCTAssertEqual(show(.run(3)), [folder + "/gone.txt"])
        XCTAssertEqual(show(.run(2)), [folder])
        XCTAssertEqual(show(.run(1)), [folder + "/gone.txt"])
        XCTAssertEqual(show(.everything), [folder + "/gone.txt"])

        // Of several, only those that are there. Their folder would be much more than what was selected.
        try select("gone.txt", "file.txt")
        XCTAssertEqual(show(.run(2)), [folder + "/file.txt"])
        XCTAssertEqual(show(.run(3)), [folder + "/file.txt", folder + "/gone.txt"])

        // What the user selects then is what counts from there on.
        XCTAssertEqual(show(.run(2)), [folder + "/file.txt"])
        try select("folder")
        XCTAssertEqual(show(.run(3)), [folder])
        outline.deselectAll(nil)
        XCTAssertEqual(show(.everything), [])

        // In view, also far down and when the order changes.
        try select("290.txt")
        XCTAssertEqual(show(.run(1)), [folder])
        XCTAssertTrue(isInView())
        XCTAssertEqual(show(.run(5)), [folder + "/290.txt"])
        XCTAssertTrue(isInView())
        outline.sortDescriptors = [NSSortDescriptor(key: "name", ascending: false)]
        XCTAssertEqual(selected(), [folder + "/290.txt"])
        XCTAssertTrue(isInView())

        // Searching shows other files for a while.
        c.parent.search = "file"
        c.follow()
        XCTAssertEqual(selected(), [])
        c.parent.search = "90"
        c.follow()
        XCTAssertEqual(selected(), [folder + "/290.txt"])
        c.parent.search = ""
        c.follow()
        XCTAssertEqual(selected(), [folder + "/290.txt"])
        XCTAssertTrue(isInView())
    }

    func testOlderAndNewerBackup() {
        let runs = [3, 2, 1].map { RunInfo(id: $0, started: Date(), finished: Date(), complete: true) }
        XCTAssertEqual(RecoveryTab.step(.everything, 1, in: runs), .run(3))
        XCTAssertEqual(RecoveryTab.step(.run(3), 1, in: runs), .run(2))
        XCTAssertNil(RecoveryTab.step(.run(1), 1, in: runs))
        XCTAssertEqual(RecoveryTab.step(.run(1), -1, in: runs), .run(2))
        XCTAssertEqual(RecoveryTab.step(.run(3), -1, in: runs), .everything)
        XCTAssertNil(RecoveryTab.step(.everything, -1, in: runs))
        XCTAssertNil(RecoveryTab.step(.everything, 1, in: []))
    }

    /// Three years with a backup every two hours.
    @MainActor func testMenuWithBackups() throws {
        _ = NSApplication.shared  // it sends what is chosen in a menu, and this test can be the only one in its process
        let calendar = Calendar.current, now = Date(), today = calendar.startOfDay(for: now), noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: now)!
        var runs: [RunInfo] = [], id: Int64 = 20_000
        func add(_ date: Date) { runs.append(RunInfo(id: id, started: date, finished: date, complete: true)); id -= 1 }
        for day in 0..<1095 { for hour in 0..<12 { add(calendar.date(byAdding: .day, value: -day, to: noon)! - Double(hour) * 3600) } }
        let groups = MomentGroup.all(runs, now: now)
        XCTAssertEqual(groups.count, 3)
        XCTAssertEqual(groups[0].count, 7)
        XCTAssertEqual(groups[0].prefix(2).map(\.title), [Format.day(now), Format.day(today - 3600)])
        XCTAssertTrue((11...12).contains(groups[1].count), "\(groups[1].count)")
        XCTAssertTrue((2...3).contains(groups[2].count), "\(groups[2].count)")
        func all(_ g: MomentGroup) -> [RunInfo] { g.runs + g.groups.flatMap(all) }
        XCTAssertEqual(groups.joined().flatMap(all).map(\.id), runs.map(\.id), "each one once, newest first")
        // Made while the clock was ahead. That isn't "this week".
        let ahead = RunInfo(id: 30_000, started: now, finished: calendar.date(byAdding: .year, value: 2, to: now)!, complete: true)
        XCTAssertEqual(MomentGroup.all([ahead] + runs, now: now)[1].first.map(all)?.map(\.id), [30_000])
        XCTAssertEqual(MomentGroup.all([]).count, 0)

        var moment = Moment.run(runs[500].id)
        let menu = MomentMenu(runs: runs, moment: .init(get: { moment }, set: { moment = $0 }), title: ""), c = menu.makeCoordinator()
        func checked(_ m: NSMenu) -> NSMenuItem? { m.items.first { $0.state == .on } }
        c.menuNeedsUpdate(c.menu)
        XCTAssertEqual(c.menu.items.first?.title, "Everything, also deleted files")
        XCTAssertLessThan(c.menu.items.count, 29)
        // Following the checkmarks leads to the one that is shown.
        var last = c.menu, steps = 0
        while let sub = checked(last)?.submenu { c.menuNeedsUpdate(sub); last = sub; steps += 1 }
        XCTAssertEqual(steps, 2, "a month and a day")
        XCTAssertEqual(last.items.count, 12)
        XCTAssertEqual(checked(last)?.title, Format.time(runs[500].finished))
        last.performActionForItem(at: 0)
        wait("chosen") { moment != .run(runs[500].id) }
        XCTAssertEqual(moment, .run(runs[492].id))
        c.menu.performActionForItem(at: 0)
        wait("chosen") { moment == .everything }
        // Without deleted files, right at the top.
        XCTAssertEqual(c.menu.items[1].title, "Newest backup, without deleted files")
        c.menu.performActionForItem(at: 1)
        wait("chosen") { moment == .run(runs[0].id) }
        c.menuNeedsUpdate(c.menu)
        XCTAssertEqual(c.menu.items.filter { $0.state == .on }.map(\.title), ["Newest backup, without deleted files", Format.day(now)])
        let empty = MomentMenu(runs: [], moment: .constant(.everything), title: "").makeCoordinator()
        empty.menuNeedsUpdate(empty.menu)
        XCTAssertEqual(empty.menu.items.map(\.title), ["Everything, also deleted files"])
    }

    @MainActor func testTabsHaveIcons() throws {
        final class Box: ObservableObject { @Published var tab = BackupView.Tab.recovery }
        struct Holder: View {
            @ObservedObject var box: Box
            var body: some View { TabPicker(tab: $box.tab) }
        }
        let box = Box(), window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Holder(box: box))
        window.orderBack(nil)
        defer { window.close() }
        func find(_ view: NSView?) -> NSSegmentedControl? { view as? NSSegmentedControl ?? view?.subviews.lazy.compactMap(find).first }
        wait("tabs") { find(window.contentView) != nil }
        let control = try XCTUnwrap(find(window.contentView))
        XCTAssertEqual((0..<control.segmentCount).map { control.label(forSegment: $0) }, ["Backup", "Recovery", "Log"])
        for i in 0..<control.segmentCount { XCTAssertNotNil(control.image(forSegment: i), "\(i)") }
        XCTAssertEqual(control.selectedSegment, 1)
        control.selectedSegment = 2
        _ = NSApplication.shared.sendAction(try XCTUnwrap(control.action), to: control.target, from: control)
        wait("chosen") { box.tab == .log }
        // Something else can also go to a tab, such as a file from Finder.
        box.tab = .backup
        wait("follows") { control.selectedSegment == 0 }
    }

    @MainActor func testPurge() throws {
        let model = try makeBackup()
        try FileManager.default.removeItem(atPath: source + "/folder")
        model.backUp()
        wait("backup") { !model.isBusy }
        let (outline, c) = tree(model), folder = try XCTUnwrap(node(outline, "folder")), menu = NSMenu()
        XCTAssertTrue(folder.item.isDeleted)
        c.fill(menu, for: folder)
        XCTAssertEqual(menu.items.map(\.title), ["Recover Folder", "Recover Folder To…", "", "Delete from Backup…"])
        XCTAssertEqual(BackupModel.explain(purge: try model.repo.cleanup(dryRun: true, purging: folder.path), isFolder: true).components(separatedBy: "\n")[0],
                       "All 2 files in it, with 5 versions, can't be restored any more. This can't be undone.")

        var plan = CleanupReport()
        (plan.purgedFiles, plan.expiredVersions) = (1, 1)
        XCTAssertEqual(BackupModel.explain(purge: plan, isFolder: false),
                       "Its only version can't be restored any more. This can't be undone.\n\nThis doesn't free any space, because other files in the backup have the same contents.")
        (plan.expiredVersions, plan.purgedBytes) = (3, 5_000_000)
        XCTAssertEqual(BackupModel.explain(purge: plan, isFolder: false),
                       "None of its 3 versions can be restored any more. This can't be undone.\n\nIt uses 5 MB. That space is freed by a later cleanup, when enough around it is unused too.")
        (plan.bytesBefore, plan.bytesAfter) = (9_000_000_000, 6_000_000_000)
        XCTAssertEqual(BackupModel.explain(purge: plan, isFolder: true),
                       "The only file in it, with 3 versions, can't be restored any more. This can't be undone.\n\nThis frees about 3 GB.")
    }

    @MainActor func testNumberField() throws {
        let days = 1...3650
        var n = 180, seen = [n]
        for _ in 0..<20 { n = NumberField.next(n, up: false, 10, days); seen.append(n) }
        XCTAssertEqual(Array(seen.prefix(3)) + seen.suffix(3), [180, 170, 160, 1, 1, 1])
        for _ in 0..<18 { n = NumberField.next(n, up: true, 10, days) }
        XCTAssertEqual(n, 180, "back to where it was")
        XCTAssertEqual(NumberField.next(185, up: false, 10, days), 180)
        XCTAssertEqual(NumberField.next(3650, up: true, 10, days), 3650)
        XCTAssertEqual(NumberField.next(0, up: false, 1, 0...3650), 0)
        XCTAssertEqual(NumberField.next(7, up: true, 1, 0...3650), 8)
        XCTAssertEqual(["180", " 45 ", "0", "99999", "99999999999999999999", "", "x"].map { NumberField.read($0, days) }, [180, 45, 1, 3650, 3650, nil, nil])

        // Typed in the real field, without leaving it.
        final class Box: ObservableObject { @Published var value = 180 }
        struct Host: View {
            @ObservedObject var box: Box
            var body: some View { Form { NumberField(title: "Keep for", unit: "day", value: $box.value, range: 1...3650, step: 10) }.frame(width: 400, height: 100) }
        }
        let box = Box(), window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: Host(box: box))
        window.orderBack(nil)
        func find(_ view: NSView?) -> NSTextField? { (view as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? view?.subviews.lazy.compactMap(find).first }
        wait("field") { find(window.contentView)?.stringValue == "180" }
        let field = try XCTUnwrap(find(window.contentView))
        window.makeFirstResponder(field)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        func type(_ text: String) { editor.selectAll(nil); editor.insertText(text, replacementRange: editor.selectedRange()); RunLoop.main.run(until: Date() + 0.1) }
        type("45")
        XCTAssertEqual(box.value, 45)
        type("")
        XCTAssertEqual(box.value, 45, "nothing typed yet")
        type("5000")
        XCTAssertEqual(box.value, 3650)
        box.value = 20
        RunLoop.main.run(until: Date() + 0.1)
        XCTAssertEqual(field.stringValue, "20")
    }

    @MainActor func testWhatList() throws {
        let model = try makeBackup()
        func add(_ name: String, _ size: Int) throws {
            try FileManager.default.createDirectory(atPath: ((source + "/" + name) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try write(name, String(repeating: "x", count: size))
        }
        for i in 1...12 { try add("many/\(i)/file", i) }
        try add("big/file", 5000)
        try add("big/part/file", 700)
        try add("big/part/inner/file", 40)
        try add("loose", 100)
        model.backUp()
        wait("backup") { !model.isBusy }
        var open = WhatList.Open()
        /// Such as "  file 9". Without the folder that the test is in.
        func lines(_ sizes: Bool = true) throws -> [String] {
            WhatList.lines(model, sizes ? try model.repo.folderSizes(at: .everything) : nil, open).map { l in
                let end = switch l.kind { case .left: " left"; case .new: " new"; case .folder(canOpen: false): " closed"; default: "" }
                return String(repeating: "  ", count: l.depth) + ((l.title as NSString).lastPathComponent) + (l.size.map { " \($0)" } ?? "") + end
            }
        }
        // 9 in "folder", 78 in "many".
        XCTAssertEqual(try lines(), ["source 5927"])
        XCTAssertEqual(try lines(false), ["source"])
        open.folders = [source, source + "/big", source + "/folder"]
        XCTAssertEqual(try lines(), ["source 5927", "  big 5740", "    part 740", "    1 file 5000", "  many 78", "  folder 9", "    1 file 9", "  1 file 100"])
        open.folders = [source, source + "/many"]
        XCTAssertEqual(try lines(), ["source 5927", "  big 5740", "  many 78"] + (3...12).reversed().map { "    \($0) \($0)" } + ["    2 smaller folders… 3", "  folder 9", "  1 file 100"])
        open.complete = [source + "/many"]
        XCTAssertEqual(try lines().count, 17)

        // Unticked and new ones. It is so at once, and after the next backup.
        var config = model.config
        try FileManager.default.createDirectory(atPath: root + "/new", withIntermediateDirectories: true)
        config.sources = [root + "/new", source]
        config.excludedPaths = [source + "/big/part", source + "/loose", source + "/many"]
        try model.save(config)
        open = .init(folders: [source, source + "/big"])
        let expected = ["source 5009", "  big 5000", "    1 file 5000", "    part left", "  folder 9", "  loose left", "  many left"]
        XCTAssertEqual(try lines(), expected + ["new new"])
        try FileManager.default.removeItem(atPath: root + "/new")
        model.backUp()
        wait("backup") { !model.isBusy }
        XCTAssertEqual(try lines(), expected + ["new new"])

        config.excludedPaths = (1...12).map { source + "/many/\($0)" }
        try model.save(config)
        model.backUp()
        wait("backup") { !model.isBusy }
        open.folders = [source + "/many", source]
        XCTAssertEqual(try lines().suffix(13), (1...10).map { "    \($0) left" } + ["    2 more that aren't included…", "  1 file 100", "new new"])
    }

    /// The user that builds the releases never logs in, and has no pasteboard to hand over files with,
    /// and no windows in front of other windows.
    private static var isLoggedIn: Bool {
        var session = SecuritySessionId(), attributes = SessionAttributeBits()
        return SessionGetInfo(callerSecuritySession, &session, &attributes) == errSecSuccess && attributes.contains(.sessionHasGraphicAccess)
    }

    @MainActor func testFinderServices() throws {
        guard Self.isLoggedIn else { throw XCTSkip("needs a user who is logged in") }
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

    /// Computers that are set up at different times don't start together.
    @MainActor func testStartOfTheSchedule() throws {
        func at(_ hour: Int, _ minute: Int) -> Date { Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date())! }
        var s = SchedulePage.choosing(.hours, nil, now: at(21, 53))
        XCTAssertEqual(s.start, 21 * 60 + 55)
        XCTAssertEqual(SchedulePage.describe(s), "Every 4 hours, from " + at(1, 55).formatted(date: .omitted, time: .shortened))
        XCTAssertEqual(SchedulePage.choosing(.hours, nil, now: at(10, 15)).start, 615)
        XCTAssertEqual(SchedulePage.choosing(.hours, nil, now: at(23, 58)).start, 0)
        // What was set stays.
        s.start = 30
        XCTAssertEqual(SchedulePage.choosing(.hours, SchedulePage.choosing(.daily, s)).start, 30)
        XCTAssertNil(SchedulePage.choosing(.daily, nil).start)
        XCTAssertNil(SchedulePage.choosing(.hours, Schedule()).start, "an existing one that starts at midnight")
        XCTAssertEqual(SchedulePage.describe(Schedule()), "Every 4 hours")
    }

    /// What isn't in a backup can be included from there.
    @MainActor func testIncludeFromFinder() throws {
        let app = AppModel(home: try makeBackup().home), backup = try XCTUnwrap(app.selected)
        func make(_ path: String) throws -> String {
            try FileManager.default.createDirectory(atPath: root + "/" + (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(path.utf8).write(to: URL(fileURLWithPath: root + "/" + path))
            return root + "/" + path
        }
        func accept(_ title: String = "Include and Back Up") throws {
            let choice = try XCTUnwrap(app.message?.choices.first { $0.title == title }, app.message?.text ?? "no message")
            app.message = nil
            choice.action()
            wait("backed up") { !backup.isBusy }
            XCTAssertNil(app.message?.text)
            XCTAssertNil(backup.message?.text)
        }
        // A folder.
        let film = try make("Movies/film.mov"), movies = root + "/Movies"
        app.backUp([movies])
        XCTAssertEqual(app.message?.title, "“Movies” isn't backed up")
        XCTAssertTrue(app.message!.text.hasSuffix("Do you want to include the folder “Movies”, with everything in it?"), app.message!.text)
        XCTAssertEqual(backup.config.sources, [source], "not without asking")
        try accept()
        XCTAssertEqual(backup.config.sources, [movies, source])
        XCTAssertEqual(try app.home.load("Test").sources, [movies, source])
        XCTAssertNotNil(backup.repo.entry(for: film))

        // A file, when restoring: the folder that it is in.
        let song = try make("Music/song.mp3")
        app.showInRecovery([song])
        XCTAssertEqual(app.message?.title, "“song.mp3” isn't in a backup yet")
        XCTAssertTrue(app.message!.text.hasSuffix("Do you want to include the folder “Music”, with everything in it, from now on?"), app.message!.text)
        try accept()
        XCTAssertEqual(backup.config.sources, [movies, root + "/Music", source])
        app.showInRecovery([song])
        XCTAssertNil(app.message?.text)
        XCTAssertEqual(backup.showing?.path, song)

        // An unticked folder in one that is included. An exclusion can't be helped this way.
        var config = backup.config
        config.excludedPaths = [source + "/folder"]
        try backup.save(config)
        try write(".DS_Store", "x")
        app.backUp([source + "/folder", source + "/.DS_Store"])
        XCTAssertTrue(app.message!.text.contains("the folder “folder”, with"), app.message!.text)
        try accept()
        XCTAssertEqual(backup.config.excludedPaths, [])
        app.backUp([source + "/.DS_Store"])
        XCTAssertEqual(app.message?.choices.count, 0, app.message!.text)
        app.message = nil

        // Several at once, while a backup runs: they are in the next one, which follows by itself.
        let one = try make("One/a"), two = try make("Two/deep/b")
        app.backUp([one, root + "/Two", root + "/Two/deep"])
        XCTAssertTrue(app.message!.text.contains("the folders “One” and “Two”, with everything in them?"), app.message!.text)
        let choice = try XCTUnwrap(app.message?.choices.first)
        app.message = nil
        backup.backUp()
        XCTAssertTrue(backup.isBusy)
        choice.action()
        wait("both") { !backup.isBusy && backup.repo.entry(for: two) != nil }
        XCTAssertNotNil(backup.repo.entry(for: one))

        // With a second backup, there is a button for each. Neither for the backup itself.
        _ = try Repository.create(BackupConfig(name: "Other", destination: root + "/share/Other.turnbacktime", sources: [source]), password: "x", home: app.home, iterations: 1000)
        app.reload()
        app.backUp([try make("Three/c")])
        XCTAssertEqual(app.message?.choices.map(\.title).sorted(), ["Include in “Other”", "Include in “Test”"])
        try accept("Include in “Test”")
        XCTAssertEqual(app.selection, "Test")
        app.backUp([backup.config.destination])
        XCTAssertEqual(app.message?.choices.map(\.title), ["Include and Back Up"], "only the other one can have it")
        app.message = nil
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
        XCTAssertEqual(version.items.map(\.title), ["Recover To…", "Open a Copy", "Compare with This Mac's File"], "never over a file of this Mac")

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

    /// What was made without the drive gets other numbers when another computer changed the backup, while they are on screen.
    @MainActor func testVersionsOnScreenDuringAMerge() throws {
        let model = try makeBackup(), path = source + "/folder/file.txt"
        rename(root + "/share", root + "/unplugged")
        try write("folder/file.txt", "without the drive")
        model.backUp()
        wait("backup") { !model.isBusy }
        let chosen = try model.repo.versions(of: path)[0]

        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 720, height: 440), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: VersionsSheet(backup: model, path: path))
        window.orderBack(nil)
        defer { window.close() }
        func find(_ view: NSView?) -> NSTableView? { view as? NSTableView ?? view?.subviews.lazy.compactMap(find).first }
        wait("versions") { find(window.contentView)?.numberOfRows == 4 }
        let table = try XCTUnwrap(find(window.contentView))
        wait("the newest is selected") { table.selectedRow == 0 }

        rename(root + "/unplugged", root + "/share")
        try write("folder/file.txt", "newer")
        _ = try addAnother(to: model)
        XCTAssertNil(model.message?.text)
        wait("the new one is shown as well") { table.numberOfRows == 5 }
        wait("the same one is still selected") { table.selectedRow == 1 }
        let now = try model.repo.versions(of: path)
        XCTAssertNotEqual(now[1].id, chosen.id)
        XCTAssertEqual(VersionsSheet.find(chosen, in: now), now[1].id)
        XCTAssertNil(VersionsSheet.find(chosen, in: Array(now[2...])))
        XCTAssertThrowsError(try Restore.run(model.repo, path: path, selection: .version(chosen.id), to: root + "/old")) { XCTAssertTrue("\($0)".contains("has no version"), "\($0)") }
    }

    /// What is shown stays the same backup, also when its number changes in a merge.
    func testShownMomentAfterAMerge() {
        let (one, two, others) = (Date(timeIntervalSince1970: 1), Date(timeIntervalSince1970: 2), Date(timeIntervalSince1970: 3))
        let old: [Int64: Date] = [1: one, 2: two]
        XCTAssertEqual(RecoveryTab.find(.run(2), old, in: [1: one, 2: others, 3: two]), .run(3))
        XCTAssertEqual(RecoveryTab.find(.run(2), old, in: [1: one, 2: others]), .everything)
        XCTAssertEqual(RecoveryTab.find(.run(1), old, in: old), .run(1))
        XCTAssertEqual(RecoveryTab.find(.everything, old, in: [:]), .everything)
    }

    /// What another computer backed up since is shown without a backup of this Mac.
    @MainActor func testNewBackupsOfAnotherComputer() throws {
        let model = try makeBackup(), window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 800, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        let home = Home(path: root + "/Studio Mac"), files = root + "/studio"
        func write(_ name: String) throws { try Data("only there".utf8).write(to: URL(fileURLWithPath: files + "/" + name)) }
        try FileManager.default.createDirectory(atPath: files, withIntermediateDirectories: true)
        try write("theirs.txt")
        let repo = try Repository.connect(to: model.config.destination, password: "secret", as: .new(sources: [files]), home: home)
        let theirs = try BackupModel(name: "Test", home: home)
        XCTAssertEqual(theirs.noPlace?.contains("no backup in “Test” yet"), true)
        XCTAssertNil(node(tree(theirs).0, "file.txt"), "that is of another computer")
        _ = try Backup.run(repo)

        // Looking doesn't get in the way of a backup.
        XCTAssertEqual(model.others.count, 0)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RecoveryTab(backup: model))
        window.orderBack(nil)
        defer { window.close() }
        wait("looks") { model.isHearing }
        model.backUp()
        wait("backup") { !model.isBusy && !model.isHearing }
        XCTAssertNil(model.message?.text)
        XCTAssertEqual(model.others.map(\.name), ["Studio Mac"])

        try write("later.txt")
        _ = try Backup.run(Repository(named: "Test", home: home))
        model.viewing = model.others[0].id
        XCTAssertNil(node(tree(model).0, "later.txt"))
        wait("looks") { model.isHearing }
        wait("has looked") { !model.isHearing }
        XCTAssertNotNil(node(tree(model).0, "later.txt"))
        XCTAssertNil(model.whyOld)

        rename(root + "/share", root + "/unplugged")
        model.lookForNew()
        wait("has looked") { !model.isHearing }
        XCTAssertEqual(model.whyOld, "The backup drive isn't connected")
        XCTAssertNotNil(node(tree(model).0, "later.txt"), "what is known stays")

        // What waits here has to be copied first. The backup that does it is the end of that note.
        try self.write("folder/file.txt", "without the drive")
        model.backUp()
        wait("backup") { !model.isBusy && !model.isHearing }
        rename(root + "/unplugged", root + "/share")
        model.lookForNew()
        wait("has looked") { !model.isHearing }
        XCTAssertEqual(model.whyOld?.contains("wait on this Mac"), true)
        model.backUp()
        wait("backup") { !model.isBusy && !model.isHearing }
        XCTAssertNil(model.whyOld)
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

    func testFormerNames() {
        for (from, to, former) in [
            ("/u/a/draft.txt", "/u/a/final.txt", "draft.txt"), ("/u/photos/1.jpg", "/u/pictures/1.jpg", "photos/1.jpg"), ("/u/old/x/1.jpg", "/u/new/x/1.jpg", "old/x/1.jpg"),
            ("/u/a/1.jpg", "/u/a/sub/1.jpg", "a/1.jpg"), ("/u/a/sub/1.jpg", "/u/a/1.jpg", "sub/1.jpg"), ("/u/a/1.jpg", "/u/a/sub/2.jpg", "1.jpg"), ("/1", "/a/1", "1"),
        ] { XCTAssertEqual(Change(id: 1, path: to, kind: .renamed, size: 1, from: from).former, former, "\(from) \(to)") }
        XCTAssertNil(Change(id: 1, path: "/a", kind: .new, size: 1).former)
        XCTAssertEqual(Change(id: 1, path: "/u/b/1", kind: .renamed, size: 1, from: "/u/a/1").explanation, "Moved from /u/a/1")
        XCTAssertEqual(Change(id: 1, path: "/u/b/2", kind: .renamed, size: 1, from: "/u/a/1").explanation, "Renamed from /u/a/1")
    }

    @MainActor func testLateBackups() throws {
        let model = try makeBackup()
        XCTAssertNil(model.lateness())
        func day(_ n: Double) -> Date { Date() + n * 86400 }
        XCTAssertNil(model.lateness(day(2.9)))
        XCTAssertEqual(model.lateness(day(4.1)), "Not backed up for 4 days")
        rename(root + "/share", root + "/unplugged")
        try write("file.txt", "without the drive")
        model.backUp()
        wait("backup") { !model.isBusy }
        XCTAssertEqual(model.lateness(day(3.1)), "Nothing copied to the drive for 3 days")
        rename(root + "/unplugged", root + "/share")
        var config = model.config
        config.remindDays = 0
        XCTAssertFalse(config.needsAgent)
        try model.save(config)
        XCTAssertNil(model.lateness(day(50)))

        _ = try addAnother(to: model)
        model.refresh()
        let other = try XCTUnwrap(model.others.first), last = try XCTUnwrap(model.othersLastRun[other.id])
        XCTAssertNil(other.daysLate(since: last, last + 6 * 86400))
        XCTAssertEqual(other.daysLate(since: last, last + 8 * 86400), 8)
        // Late is what it was at the last backup of this Mac.
        XCTAssertEqual(model.lateOthers, [])
        let catalog = try Repository(model.config, home: model.home).catalog
        try catalog.db.run("UPDATE runs SET finished=finished-8*86400 WHERE computer=?", [.int(other.id)])
        model.refresh()
        XCTAssertEqual(model.lateOthers, [other.id])
        try catalog.db.run("UPDATE runs SET complete=0 WHERE computer=?", [.int(other.id)])
        model.refresh()
        XCTAssertEqual([model.othersLastRun.count, model.lateOthers.count], [0, 0], "it only just began")
        XCTAssertEqual(Blocked(), Blocked(background: false, notifications: false), "tests never ask macOS")
        var answered = false
        Blocked.look(model.home) { _ in answered = true }
        RunLoop.main.run(until: Date() + 0.2)
        XCTAssertFalse(answered)
    }

    /// Longer names and lists fit when the settings are larger.
    @MainActor func testSettingsCanBeResized() throws {
        // Not in a sheet: that only opens when somebody is logged in, which nobody is where releases are built.
        let model = try makeBackup(), app = AppModel(home: model.home), larger = NSSize(width: 1000, height: 640)
        for page in SettingsSheet.Page.allCases {
            let host = NSHostingView(rootView: SettingsSheet(backup: model, page: page).environmentObject(app))
            XCTAssertEqual(host.intrinsicContentSize, ResizableSheet.minimum, "\(page) opens at the same size, whatever is on it")
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: ResizableSheet.minimum), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(window.styleMask.contains(.resizable))
            NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: window)
            XCTAssertEqual(window.contentMinSize, ResizableSheet.minimum)
            window.setContentSize(larger)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date() + 0.1)
            XCTAssertEqual(host.frame.size, larger, "\(page)")
        }

        let screen = NSSize(width: 1500, height: 900)
        XCTAssertEqual(ResizableSheet.size(saved: nil, screen: screen), ResizableSheet.minimum)
        XCTAssertEqual(ResizableSheet.size(saved: NSStringFromSize(larger), screen: screen), larger)
        XCTAssertEqual(ResizableSheet.size(saved: "{3000, 100}", screen: screen), NSSize(width: 1500, height: 520))
        XCTAssertEqual(ResizableSheet.size(saved: "nonsense", screen: nil), ResizableSheet.minimum)
    }

    func testLeavingOut() {
        var c = BackupConfig(name: "a", destination: "/b", sources: ["/s"], excludedPaths: ["/s/x/1", "/s/x1", "/s/y"])
        c = c.leavingOut(["/s/x", "/s/z", "/s/y"])
        XCTAssertEqual(c.excludedPaths, ["/s/x", "/s/x1", "/s/y", "/s/z"])
        XCTAssertEqual(c.leavingOut(["/s/a/b", "/s/a"]).excludedPaths, ["/s/a", "/s/x", "/s/x1", "/s/y", "/s/z"], "not what is in it as well")
        var folders = FolderSelection(included: c.sources, excluded: c.excludedPaths)
        folders.stopLeavingOut("/s/x")
        XCTAssertEqual([folders.included, folders.excluded], [["/s"], ["/s/x1", "/s/y", "/s/z"]])
    }

    /// The right-click menu of what a backup did with every file.
    @MainActor func testExcludeWhatChanged() throws {
        let model = try makeBackup(), folder = source + "/folder"
        func change(_ name: String, _ kind: Change.Kind) -> Change { Change(id: Int64(name.hashValue), path: folder + "/" + name, kind: kind) }
        let changed = change("file.txt", .changed), deleted = change("gone.txt", .deleted)
        let both = ExcludeMenu([changed, deleted], model), gone = ExcludeMenu([deleted], model)
        XCTAssertEqual([both.items, both.folders], [[changed.path], [folder]])
        XCTAssertEqual([gone.items, gone.folders], [[], [folder]], "what is deleted can't be excluded, its folder can")
        XCTAssertEqual([both.isOne, gone.isOne], [false, true])
        model.untick(both.items)
        XCTAssertEqual(ExcludeMenu([changed], model).items, [])
        let last = try XCTUnwrap(model.activity.first)
        var list = ChangeList()
        list.changes = [changed, deleted]
        for tab in [ChangesView.Tab.all, .only(.changed), .only(.deleted)] { show(ChangesView(backup: model, activity: last, tab: .constant(tab), list: list)) }

        // Every file of a large backup at once.
        let many = (0..<20_000).map { change("\($0 % 100)/\($0)", .new) }, start = Date()
        let menu = ExcludeMenu(many, model)
        XCTAssertEqual([menu.items.count, menu.folders.count], [20_000, 1])
        XCTAssertEqual(model.config.leavingOut(menu.items).excludedPaths.count, 20_001)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    /// The right-click menu of the files that failed in the Log.
    @MainActor func testExcludeWhatFailed() throws {
        let model = try makeBackup()
        let folder = source + "/folder"
        try FileManager.default.createDirectory(atPath: folder + "/deep", withIntermediateDirectories: true)
        try write("folder/deep/secret.txt", "secret")
        try write("folder/deep/other.txt", "other")
        let secret = folder + "/deep/secret.txt", patterns = model.config.exclude
        model.backUp()
        wait("backup") { !model.isBusy }
        chmod(secret, 0)
        defer { chmod(secret, 0o644) }
        model.backUp()
        wait("backup") { !model.isBusy }
        let last = try XCTUnwrap(model.activity.first), failures = Failure.sorted(from: last.warnings).failures
        XCTAssertEqual(failures.map(\.path), [secret])

        var menu = ExcludeMenu(failures, model)
        XCTAssertEqual(menu.items, [secret])
        XCTAssertEqual(menu.folders, [folder + "/deep", folder])
        XCTAssertEqual(ExcludeMenu([Failure(path: source, isFolder: true, code: EPERM), Failure(path: "/elsewhere/x", isFolder: false, code: EPERM)], model).items, [], "a source can't be excluded")
        model.untick(menu.items)
        XCTAssertEqual(model.config.excludedPaths, [secret])
        XCTAssertEqual(model.config.exclude, patterns)
        menu = ExcludeMenu(failures, model)
        XCTAssertEqual(menu.items, [], "it is already")
        XCTAssertEqual(menu.folders, [folder + "/deep", folder], "a whole folder still can be")
        show(ChangesView(backup: model, activity: last, tab: .constant(.failed)))
        model.backUp()
        wait("backup") { !model.isBusy }
        XCTAssertEqual(model.activity.first?.warnings, [])
        XCTAssertEqual(try model.repo.versions(of: folder + "/deep/other.txt").first?.isCurrent, true)

        // The folder replaces the file in it. What was backed up before is kept.
        model.untick([folder + "/deep"])
        XCTAssertEqual(model.config.excludedPaths, [folder + "/deep"])
        model.backUp()
        wait("backup") { !model.isBusy }
        XCTAssertEqual(try model.repo.versions(of: folder + "/deep/other.txt").map(\.isCurrent), [false])
        for paths in [true, false] {
            show(ExclusionsPage(config: .constant(model.config), patterns: .constant(""), folders: .constant(FolderSelection(included: [source], excluded: model.config.excludedPaths)), showsPaths: paths))
        }

        let blocked = [Failure(path: folder + "/deep/a", isFolder: true, code: EPERM), Failure(path: folder + "/b", isFolder: true, code: EPERM), Failure(path: folder + "/c", isFolder: false, code: EACCES)]
        XCTAssertEqual(LogDetails.blocked(blocked, model.config), 1, "not what is excluded by now")
    }

    @MainActor func testLog() throws {
        let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        func entry(_ hoursAgo: Double, _ change: (inout Activity) -> Void = { _ in }) -> Activity {
            let finished = noon - hoursAgo * 3600
            var a = Activity(started: finished - 60, finished: finished, run: RunInfo(id: 1, started: finished - 60, finished: finished, complete: true))
            change(&a)
            return a
        }
        func failed(_ text: String, _ cause: Activity.Cause? = nil) -> (inout Activity) -> Void { { ($0.run, $0.error, $0.cause) = (nil, text, cause) } }
        let all = [
            entry(0) { ($0.run!.newFiles, $0.run!.changedFiles, $0.run!.removedFiles) = (1234, 1, 2) },
            entry(1), entry(1),  // the same time twice
            entry(2) { $0.run!.changedFiles = 3; $0.offline = true; $0.warnings = ["a", "b"]; $0.waitingFiles = 2; $0.waitingPaths = ["/a"] },
            entry(24, failed("It broke\nbadly")), entry(25, failed("away", .unreachable)), entry(26, failed("busy", .busy)),
            entry(49) { $0.cancelled = true; $0.error = "Stopped"; $0.run = nil }, entry(50) { $0.run = nil },
            entry(51) { ($0.run!.newFiles, $0.run!.removedFiles, $0.renamedFiles) = (5, 3, 3) },
            entry(52) { ($0.run!.newFiles, $0.run!.changedFiles, $0.run!.removedFiles, $0.renamedFiles) = (2, 1, 4, 2) },
        ]
        let days = LogDay.days(all)
        XCTAssertEqual(days.map(\.entries.count), [4, 3, 4])
        XCTAssertEqual(days[0].title, Format.day(Date()))
        XCTAssertEqual(days.flatMap(\.entries).map(\.summary), [
            "\(1234.formatted()) new, 1 changed, 2 deleted", "Nothing new", "Nothing new", "3 changed, kept on this Mac, 2 warnings",
            "It broke", "No connection to the drive", "Waiting for another computer", "Stopped", "Backed up",
            "2 new, 3 renamed", "1 changed, 2 renamed, 2 deleted",
        ])
        func cleaned(_ versions: Int64, _ freed: Int64, _ change: (inout Activity) -> Void = { _ in }) -> String {
            LogDay.days([entry(0) { ($0.run, $0.cleanup) = (nil, .init(versions: versions, freed: freed)); change(&$0) }])[0].entries[0].summary
        }
        XCTAssertEqual(cleaned(0, 0), "Cleaned up, no old versions to delete")
        XCTAssertEqual(cleaned(1, 0) { $0.warnings = ["a"] }, "Cleaned up, 1 old version deleted, 1 warning")
        XCTAssertEqual(cleaned(12, 3_000_000), "Cleaned up, 12 old versions deleted, \(Format.size(3_000_000)) freed")
        XCTAssertEqual(cleaned(0, 0) { $0.error = "It broke\nbadly" }, "Cleanup failed: It broke")
        XCTAssertEqual(cleaned(0, 0) { ($0.error, $0.cancelled) = ("Stopped", true) }, "Cleanup stopped, nothing was deleted")
        func restored(_ paths: [String], _ files: Int, _ change: (inout Activity) -> Void = { _ in }) -> String {
            LogDay.days([entry(0) { ($0.run, $0.restored) = (nil, .init(paths: paths)); $0.restored!.files = files; change(&$0) }])[0].entries[0].summary
        }
        XCTAssertEqual(restored(["/x/letter.txt"], 1), "Restored “letter.txt”")
        XCTAssertEqual(restored(["/x/Letters"], 1234) { $0.restored!.skipped = 3 }, "Restored “Letters”, \(1234.formatted()) files, 3 already there")
        XCTAssertEqual(restored(["/x/a", "/x/b"], 1) { $0.warnings = ["a"] }, "Restored 2 items, 1 file, 1 warning")
        XCTAssertEqual(restored(["/x/a"], 0) { $0.restored!.skipped = 1 }, "Nothing restored of “a”, 1 already there")
        XCTAssertEqual(restored(["/x/a"], 5) { $0.restored!.failed = 2; $0.warnings = ["a", "b", "c"] }, "Restored “a”, 5 files, 2 failed")
        XCTAssertEqual(restored(["/x/a"], 5) { $0.error = "It broke\nbadly" }, "Restoring “a” failed: It broke")
        var what = Activity.Restored(paths: ["/x/a"])
        XCTAssertEqual(LogDetails.describe(what), "The newest version in the backup, restored to where it was.")
        (what.backup, what.computer, what.folder, what.overwrite) = (Date(), "Mac mini", NSHomeDirectory() + "/Desktop", true)
        XCTAssertEqual(LogDetails.describe(what), "From the backup of \(Format.dateInText(what.backup!)), of “Mac mini”, restored to ~/Desktop. This replaced files that were there.")
        let ids = days.flatMap(\.entries).map(\.id)
        XCTAssertEqual(Set(ids.map(AnyHashable.init) + days.map { AnyHashable($0.id) }).count, all.count + days.count, "days and lines too")
        // A new line on top changes nothing about the others.
        XCTAssertEqual(LogDay.days([entry(-1)] + all).flatMap(\.entries).dropFirst().map(\.id), ids)
        XCTAssertEqual(LogDay.days([entry(-1)] + all).map(\.id), days.map(\.id))

        let model = try makeBackup()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: LogTab(backup: model, open: Set(LogDay.days(model.activity).flatMap(\.entries).map(\.id))))
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.display()
    }

    /// What couldn't be read has a list of its own, and stays there when it can be read again.
    @MainActor func testFailedFiles() throws {
        let model = try makeBackup()
        try write("folder/secret.txt", "secret")
        let secret = source + "/folder/secret.txt"
        chmod(secret, 0)
        model.backUp()
        wait("backup") { !model.isBusy }
        let last = try XCTUnwrap(model.activity.first), failures = Failure.sorted(from: last.warnings).failures
        XCTAssertEqual(failures.map(\.path), [secret])
        XCTAssertEqual(LogDetails.describe(failures), "1 file couldn't be read")
        XCTAssertEqual(LogDetails.describe(failures + [Failure(path: "/a", isFolder: true, code: EPERM), Failure(path: "/b", isFolder: true, code: EPERM)]), "2 folders and 1 file couldn't be read")
        let changed = (0..<3).map { Failure(path: "/c\($0)", isFolder: false, code: nil) }
        XCTAssertEqual(LogDetails.describe(changed), "3 files changed while they were being backed up. The next backup will read them again")
        XCTAssertEqual(LogDetails.describe(failures + changed.prefix(1)), "1 file couldn't be read. 1 file changed while it was being backed up. The next backup will read it again")
        let mounted = Failure(path: source + "/DeviceFS", isFolder: true, code: nil, isOtherDisk: true)
        XCTAssertEqual(mounted.warning, "Skipped \(source)/DeviceFS: it is on another disk. Add it as a source to back it up")
        XCTAssertEqual(LogDetails.describe(failures + [mounted]), "1 file couldn't be read. 1 folder skipped because it is on another disk")
        XCTAssertEqual(ExcludeMenu([mounted], model).items, [mounted.path])
        XCTAssertEqual(ChangesView.defaultTab(for: last), .failed, "opens to Failed even when files changed too")
        var clean = last; clean.warnings = []
        XCTAssertEqual(ChangesView.defaultTab(for: clean), .all)
        for (blocked, all, start, end) in [(1, 1, "this.", "it."), (3, 3, "these.", "them."), (1, 3, "1 of these.", "it."), (2, 3, "2 of these.", "them.")] {
            let hint = LogDetails.hint(blocked, of: all)
            XCTAssertTrue(hint.hasPrefix("macOS only lets apps with Full Disk Access read \(start) ") && hint.hasSuffix(" The next backup then includes \(end)"), hint)
        }
        chmod(secret, 0o644)
        let before = model.config
        model.leaveOut([secret])
        XCTAssertEqual(model.message?.title, "TurnBackTime can read this now")
        XCTAssertEqual(model.config.excludedPaths, before.excludedPaths)

        // With one and with many, of a backup that finished and of one that didn't.
        var many = last, stopped = last
        many.warnings = (0..<300).map { "Can't open folder \(source)/\($0): Operation not permitted" }
        (stopped.run, stopped.error, stopped.cancelled) = (nil, "Stopped", true)
        var changing = last
        changing.warnings = (0..<25).map { "\(source)/\($0) changed while it was being backed up. The next backup will read it again" }
        for a in [last, many, stopped, changing] {
            for tab in [ChangesView.Tab.all, .failed, .only(.renamed)] {
                show(ChangesView(backup: model, activity: a, tab: .constant(tab)))
            }
            for access in [true, false] { show(LogDetails(backup: model, entry: LogEntry(id: .init(started: a.started, number: 0), activity: a), hasFullDiskAccess: access)) }
        }
    }

    @MainActor private func show(_ view: some View) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: view)
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.display()
    }

    /// A cleanup gets a line in the log, and changes nothing about when the last backup was.
    @MainActor func testCleanupInTheLog() throws {
        let model = try makeBackup()
        let backups = model.activity.count, last = try XCTUnwrap(model.lastSuccess).finished
        XCTAssertEqual(model.log.count, backups)
        _ = try Repository(model.config, home: model.home).cleanup()
        model.checkElsewhere()
        XCTAssertEqual(model.log.count, backups + 1)
        XCTAssertNotNil(model.log.first?.cleanup)
        XCTAssertEqual(model.activity.count, backups)
        XCTAssertEqual(model.lastSuccess?.finished, last)
    }

    /// A restore is in the log at once, also one by another process. Nothing else is read again for it.
    @MainActor func testRestoreInTheLog() throws {
        let model = try makeBackup(), lines = model.log.count, generation = model.generation, last = try XCTUnwrap(model.lastSuccess).finished
        let path = source + "/folder/file.txt"
        try FileManager.default.removeItem(atPath: path)
        model.restore([.init(path: path, selection: .latest)], elsewhere: false)
        wait("restored") { model.message != nil }
        XCTAssertEqual(model.log.count, lines + 1)
        XCTAssertEqual(model.log.first.map { LogDay.days([$0])[0].entries[0].summary }, "Restored “file.txt”")

        _ = try Restore.run(Repository(model.config, home: model.home), [.init(path: source, selection: .latest)], to: root + "/there")
        model.checkElsewhere()
        XCTAssertEqual(model.log.count, lines + 2)
        XCTAssertEqual(model.log.first?.restored?.folder, root + "/there")

        // To compare, a copy is enough.
        let version = try XCTUnwrap(model.repo.versions(of: path).last)
        model.message = nil
        model.compare(path, version: version, with: .at("/usr/bin/true"))
        wait("compared") { !model.isBusy }
        XCTAssertNil(model.message?.text)
        model.checkElsewhere()
        XCTAssertEqual(model.log.count, lines + 2)
        XCTAssertEqual(model.generation, generation)
        XCTAssertEqual(model.lastSuccess?.finished, last)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: LogTab(backup: model, open: Set(LogDay.days(model.log).flatMap(\.entries).map(\.id))))
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.display()
    }

    /// One on a schedule runs in another process. The app shows it, and can stop it.
    @MainActor func testCleanupElsewhere() throws {
        let model = try makeBackup(), program = root + "/turnback-test"
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: program)
        let other = Process()
        other.executableURL = URL(fileURLWithPath: program)
        other.arguments = ["60"]
        try other.run()
        defer { other.terminate() }
        model.home.setRunning(Running(process: other.processIdentifier, started: Date(), cleaning: true), model.name)
        model.checkElsewhere()
        guard case .cleanup = model.work else { return XCTFail("\(String(describing: model.work))") }
        XCTAssertTrue(model.isElsewhere)
        XCTAssertTrue(model.canStop)
        model.stopBackup()
        wait("stopped") { !other.isRunning }
        model.checkElsewhere()
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(model.canStop)
    }

    /// What the app tells macOS about itself is in the build script, where nothing else checks it.
    func testAppDescription() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("scripts/build-app.sh"), encoding: .utf8)
        func count(_ text: String) -> Int { script.components(separatedBy: text).count - 1 }
        XCTAssertTrue(script.contains("<key>public.filename-extension</key><array><string>turnbacktime</string></array>"), "the extension of a backup")
        // Without a context, macOS knows the actions for Finder but doesn't show them.
        XCTAssertEqual(count("<key>NSMessage</key>"), 2)
        XCTAssertEqual(count("<key>NSRequiredContext</key><dict/>"), 2)
        for action in ["restoreFiles", "backUpFiles"] {
            XCTAssertTrue(script.contains("<key>NSMessage</key><string>\(action)</string>"))
            XCTAssertTrue(AppDelegate.instancesRespond(to: NSSelectorFromString(action + ":userData:error:")), action)
        }
    }

    @MainActor func testFinishesWhenTheDriveIsBack() throws {
        let model = try makeBackup()
        model.finishWhenBack()
        XCTAssertFalse(model.isBusy)
        rename(root + "/share", root + "/away")
        try write("folder/file.txt", "without the drive")
        model.backUp()
        wait("backup") { !model.isBusy }
        XCTAssertEqual(model.activity.first?.offline, true)
        XCTAssertGreaterThan(model.summary?.waiting ?? 0, 0)
        let count = model.activity.count
        model.finishWhenBack()
        wait("looking") { model.isAway == true }
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(model.activity.count, count, "looking isn't an attempt")

        rename(root + "/away", root + "/share")
        model.finishWhenBack()
        wait("copied") { model.activity.count > count && !model.isBusy }
        XCTAssertNil(model.activity.first?.offline)
        XCTAssertNil(model.activity.first?.error)
        XCTAssertEqual(model.summary?.waiting, 0)
        XCTAssertEqual(model.isAway, false)

        // What the user didn't start doesn't interrupt with a message. It is in the log.
        rename(root + "/share", root + "/away")
        model.backUp()
        wait("backup") { !model.isBusy }
        rename(root + "/away", root + "/share")
        unlink(root + "/share/Test.turnbacktime/repository.json")
        let before = model.activity.count
        model.finishWhenBack()
        wait("failed") { model.activity.count > before && !model.isBusy }
        XCTAssertNotNil(model.activity.first?.error)
        XCTAssertNil(model.message?.text)
    }

    @MainActor func testLoginForAnExistingBackup() throws {
        let path = try makeBackup().config.destination
        XCTAssertEqual(Repository.backups(at: path), [path])
        XCTAssertEqual(Repository.backups(at: root + "/share"), [path])
        XCTAssertEqual(Repository.backups(at: source), [])
        let share = NetworkShare(host: "nas", share: "storage", user: "lars").matching(path, at: root)
        XCTAssertEqual(share?.path, "share/Test.turnbacktime")
        let other = Home(path: root + "/home2")
        XCTAssertEqual(try Repository.connect(to: path, password: "secret", as: .new(sources: [source], excludedPaths: [], followLinks: false), share: share, home: other).config.share, share)
        XCTAssertEqual(try other.load("Test").share, share)
    }

    func testFoldersComeFirst() {
        func node(_ name: String, _ isFolder: Bool, size: Int64 = 0, versions: Int = 1) -> RecoveryNode {
            RecoveryNode(item: BrowseItem(node: 0, name: name, isFolder: isFolder, isLink: false, isDeleted: false, size: size, modified: Date(timeIntervalSince1970: Double(size)), versions: versions), path: "/" + name)
        }
        let nodes = [node("b.txt", false, size: 5, versions: 2), node("zoo", true), node("a.txt", false, size: 9), node("art", true, versions: 3), node("c10", false, size: 1), node("c9", false, size: 1)]
        func names(_ key: String?, _ up: Bool = true) -> [String] {
            RecoveryTree.Coordinator.sort(nodes, by: key.map { NSSortDescriptor(key: $0, ascending: up) }).map(\.item.name)
        }
        XCTAssertEqual(names(nil), ["art", "zoo", "a.txt", "b.txt", "c9", "c10"])
        XCTAssertEqual(names("name", false), ["zoo", "art", "c10", "c9", "b.txt", "a.txt"])
        XCTAssertEqual(names("size"), ["art", "zoo", "c9", "c10", "b.txt", "a.txt"])
        XCTAssertEqual(names("size", false), ["art", "zoo", "a.txt", "b.txt", "c9", "c10"])
        XCTAssertEqual(names("versions", false).prefix(3), ["art", "zoo", "b.txt"])
        for key in ["modified", "kind"] { for up in [true, false] { XCTAssertEqual(Set(names(key, up).prefix(2)), ["art", "zoo"], key) } }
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
        var hours = model.config
        hours.schedule = SchedulePage.choosing(.hours, nil)
        try draw("schedule-hours", SchedulePage(config: .constant(hours), isShared: true).frame(width: 560, height: 480))
        let share = NetworkShare(host: "nas", share: "storage", user: "lars", path: "turnbacktime")
        try draw("network-missing", NetworkSheet(done: { _ in }, address: "nas/storage/turnbacktime", missing: NetworkLogin(share: share, password: "", tested: true, point: "")))
        try draw("network-problem", NetworkSheet(done: { _ in }, address: "nas/storage/turnbacktime",
                                                 problem: "This Mac is already connected to nas/storage as “lars”. Use that user name, or eject it in Finder first"))
        try draw("existing", ExistingSheet())
        try draw("existing-login", ExistingSheet(path: model.config.destination, share: share))
        try draw("settings", SettingsWindow())
        var studio = Computer.first
        (studio.id, studio.name) = (2, "Studio Mac")
        var usage = Repository.Usage()
        (usage.mine.files, usage.mine.bytes, usage.mine.versions, usage.mine.stored, usage.shared) = (210_000, 48_000_000_000, 350_000, 52_000_000_000, 9_000_000_000)
        var theirs = Repository.Usage.Part()
        (theirs.files, theirs.bytes, theirs.versions, theirs.stored) = (80_000, 21_000_000_000, 95_000, 14_000_000_000)
        usage.others = [2: theirs]
        for (name, known) in [("usage", usage), ("usage-unknown", nil)] {
            try draw(name, Form { Section("Contents") { UsageTable(computers: [studio], usage: known, stored: 75_000_000_000) } }.formStyle(.grouped).frame(width: 640, height: 260))
        }
        var report = BackupReport()
        (report.newFiles, report.bytesRead, report.bytesStored) = (123_553, 141_486_090_900, 127_847_111_100)
        let parts = Format.progress(report) + ["1h 6m 40s"]
        let texts = ["Backing up: " + parts.joined(separator: ", "), "Backing up: " + parts.suffix(2).joined(separator: ", ")]
        for width in [620, 500, 400] as [CGFloat] { try draw("progress-\(Int(width))", FittingText(texts: texts).padding(8).frame(width: width)) }
        _ = try Repository.create(BackupConfig(name: "Empty", destination: root + "/share/Empty.turnbacktime", sources: [source]), password: nil, home: model.home)
        let empty = try BackupModel(name: "Empty", home: model.home)
        let saved = UserDefaults.standard.string(forKey: "tab")
        defer { UserDefaults.standard.set(saved, forKey: "tab") }
        for tab in BackupView.Tab.allCases {
            UserDefaults.standard.set(tab.rawValue, forKey: "tab")
            try draw("empty-\(tab)", BackupView(backup: empty).frame(width: 800, height: 560))
            try draw("full-\(tab)", BackupView(backup: model).frame(width: 800, height: 560))
        }
        let log = try BackupModel(name: "Empty", home: model.home)
        for (n, (hours, change)) in ([
            (3, { ($0.run!.newFiles, $0.run!.changedFiles, $0.run!.bytesRead, $0.run!.bytesStored) = (12, 4, 81_000_000, 23_000_000) }),
            (4, { _ in }),
            (5, { ($0.run!.newFiles, $0.offline, $0.run!.bytesRead, $0.run!.bytesStored) = (2, true, 9_100_000, 9_000_000) }),
            (26, { ($0.run, $0.error) = (nil, "The disk is full. Make room on nas/storage, or clean up old versions of this backup, and then try it again") }),
            (28, { $0.run!.changedFiles = 1; $0.run!.bytesRead = 700_000; $0.run!.bytesStored = 120_000; $0.warnings = ["Can't open \(NSHomeDirectory())/Documents/secret.txt: Permission denied"] }),
            (52, { ($0.run!.newFiles, $0.run!.bytesRead, $0.run!.bytesStored, $0.started) = (123_553, 141_486_090_900, 127_847_111_100, $0.finished - 4000) }),
        ] as [(Double, (inout Activity) -> Void)]).enumerated() {
            let finished = Date() - hours * 3600
            var run = RunInfo(id: Int64(100 + n), started: finished - 16, finished: finished, complete: true)
            (run.totalFiles, run.totalBytes) = (123_569, 141_567_000_000)
            var a = Activity(started: finished - 16, finished: finished, run: run)
            change(&a)
            model.home.add(a, to: "Empty")
        }
        for (hours, change) in [
            (2, { $0.cleanup = .init(versions: 1240, freed: 3_400_000_000) }),
            (27, { $0.warnings = ["Damaged data in data-0003 at 48120. data-0003 is kept as it is"] }),
        ] as [(Double, (inout Activity) -> Void)] {
            var a = Activity(started: Date() - hours * 3600 - 95, finished: Date() - hours * 3600)
            a.cleanup = .init()
            change(&a)
            model.home.add(a, to: "Empty")
        }
        log.refresh()
        let lines = LogDay.days(log.log).flatMap(\.entries)
        let bar = UserDefaults.standard.object(forKey: "details")
        defer { UserDefaults.standard.set(bar, forKey: "details") }
        UserDefaults.standard.set(true, forKey: "details")
        UserDefaults.standard.set("Backup", forKey: "tab")
        try draw("details", BackupView(backup: model).frame(width: 640, height: 560))
        UserDefaults.standard.set(false, forKey: "details")
        try draw("log", LogTab(backup: log).frame(width: 800, height: 460))
        var failed = try XCTUnwrap(log.log.first { $0.warnings.count == 1 && $0.run != nil })
        failed.warnings += ["Accounts", "Application Support/AddressBook", "Application Support/Firefox", "Application Support/Google/Chrome", "Containers/com.apple.Notes", "Containers/com.apple.Safari"]
            .map { "Can't open folder \(NSHomeDirectory())/Library/\($0): Operation not permitted" }
        failed.warnings.append("\(NSHomeDirectory())/Library/Application Support/notes.db changed while it was being backed up. The next backup will read it again")
        try draw("failed", ChangesView(backup: log, activity: failed, tab: .constant(.failed)).frame(width: 780, height: 260))
        for (name, access, count) in [("failed-log", false, 8), ("failed-log-few", false, 3), ("failed-log-allowed", true, 8)] {
            var a = failed
            a.warnings = Array(a.warnings.prefix(count)).map { $0.replacingOccurrences(of: NSHomeDirectory(), with: source) }
            try draw(name, LogDetails(backup: log, entry: LogEntry(id: .init(started: a.started, number: 0), activity: a), hasFullDiskAccess: access).frame(width: 640).padding(20))
        }
        (failed.run!.newFiles, failed.run!.changedFiles, failed.run!.removedFiles, failed.renamedFiles) = (290_837, 12_345, 1_234, 123)
        for width in [560, 780, 1000] as [CGFloat] { try draw("failed-\(Int(width))", ChangesView(backup: log, activity: failed, tab: .constant(.failed)).frame(width: width, height: 200)) }
        failed.warnings = (0..<25).map { "\(NSHomeDirectory())/Library/Application Support/zen/Profiles/Default/storage/\($0).sqlite changed while it was being backed up. The next backup will read it again" }
        (failed.run!.newFiles, failed.run!.changedFiles, failed.run!.removedFiles, failed.renamedFiles) = (15, 133, 4, 0)
        try draw("changed", ChangesView(backup: log, activity: failed, tab: .constant(.failed)).frame(width: 790, height: 200))
        try draw("changed-log", LogDetails(backup: log, entry: LogEntry(id: .init(started: failed.started, number: 0), activity: failed)).frame(width: 640).padding(20))
        failed.warnings = (0..<Activity.mostWarnings).map { "Can't open folder \(NSHomeDirectory())/Library/Containers/app \($0)/Data: Operation not permitted" }
        try draw("failed-many", ChangesView(backup: log, activity: failed, tab: .constant(.failed)).frame(width: 1000, height: 200))
        try draw("log-open", LogTab(backup: log, open: [lines[0].id, lines[3].id, lines[4].id]).frame(width: 640, height: 640))
        try draw("versions", VersionsSheet(backup: model, path: source + "/folder/file.txt"))
        try draw("settings-exclusions-before", SettingsSheet(backup: model, page: .exclusions))
        var filled = model.config
        filled.exclude = DeveloperFolders.adding(to: filled.exclude)
        filled.schedule = Schedule()
        filled.schedule?.kind = .weekly
        filled.schedule?.weekdays = [2, 4, 6]
        filled.cleanupSchedule = Schedule()
        filled.cleanupSchedule?.kind = .monthly
        try model.save(filled)
        UserDefaults.standard.set("Backup", forKey: "tab")
        try draw("scheduled", BackupView(backup: model).frame(width: 800, height: 700))
        for p in SettingsSheet.Page.allCases { try draw("settings-\(p)", SettingsSheet(backup: model, page: p)) }
        model.untick([source + "/folder/file.txt"])
        try draw("changes-excluded", ChangesView(backup: model, activity: try XCTUnwrap(model.activity.last { $0.run != nil }), tab: .constant(.all)).frame(width: 780, height: 200))
        try draw("settings-large", SettingsSheet(backup: model, page: .folders).frame(width: 1000, height: 640))
        let home = NSHomeDirectory(), unticked = ["/Library/Application Support/Google/Chrome", "/Library/Mail", "/Documents/notes.txt"].map { home + $0 }
        try draw("settings-exclusions-paths", ExclusionsPage(config: .constant(model.config), patterns: .constant(""), folders: .constant(FolderSelection(included: [home], excluded: unticked)), showsPaths: true)
            .frame(width: 540, height: 460))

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
        for tab in ["Backup", "Log"] {
            UserDefaults.standard.set(tab, forKey: "tab")
            try draw("offline-\(tab)", BackupView(backup: model).frame(width: 800, height: 800))
        }
    }
}
