import AppKit
import TurnBackTimeCore

/// The entries in the right-click menu of Finder, under Services. Info.plist lists them; the
/// names of the functions have to match.
extension AppDelegate {
    @objc func restoreFiles(_ board: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        handle(board, error) { model, paths in model.showInRecovery(paths) }
    }

    @objc func backUpFiles(_ board: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        handle(board, error) { model, paths in model.backUp(paths) }
    }

    private func handle(_ board: NSPasteboard, _ error: AutoreleasingUnsafeMutablePointer<NSString>, _ action: @escaping (AppModel, [String]) -> Void) {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else {
            error.pointee = "There are no files to work with"
            return
        }
        let paths = urls.map { $0.path }
        // Finder waits until this returns, so anything that takes time or asks something comes later.
        DispatchQueue.main.async {
            self.whenReady { model in
                NSApplication.shared.activate(ignoringOtherApps: true)
                NSApplication.shared.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
                action(model, paths)
            }
        }
    }
}

extension AppModel {
    /// Shows files and folders in the Recovery tab. For one file, opens its versions.
    func showInRecovery(_ paths: [String]) {
        guard isFree() else { return }
        let holders = backups.filter { backup in paths.contains { backup.repo.entry(for: $0) != nil } }
        // The one being looked at if possible, and otherwise the one that is most up to date.
        let best = holders.first { $0.name == selection } ?? holders.max { ($0.lastSuccess?.finished ?? .distantPast) < ($1.lastSuccess?.finished ?? .distantPast) }
        guard let backup = best else {
            message = explain(paths, "\(Self.describe(paths)) in a backup yet", restoring: true)
            return
        }
        let found = paths.compactMap { backup.repo.entry(for: $0) }
        selection = backup.name
        backup.reveal = found.map(\.path)
        if found.count == 1 && !found[0].isFolder { backup.showing = .init(path: found[0].path) }
        if found.count < paths.count {
            message = explain(paths.filter { backup.repo.entry(for: $0) == nil }, "Not everything is in this backup", restoring: true)
        }
    }

    /// Starts every backup that includes one of these. A backup always looks at all its
    /// sources, which takes seconds when little has changed.
    func backUp(_ paths: [String]) {
        guard isFree() else { return }
        func includes(_ backup: BackupModel, _ path: String) -> Bool {
            if backup.config.coverage(of: path) == .included { return true }
            // It can also be in the backup because a link leads to it.
            return backup.config.followLinks && backup.config.coverage(of: path) == .outside && backup.repo.entry(for: path) != nil
        }
        let holders = backups.filter { backup in paths.contains { includes(backup, $0) } }
        if let first = holders.first {
            if !holders.contains(where: { $0.name == selection }) { selection = first.name }
            for backup in holders where !backup.isBusy { backup.backUp() }
        }
        let missing = paths.filter { path in !holders.contains { includes($0, path) } }
        if !missing.isEmpty { message = explain(missing, "\(Self.describe(missing)) backed up") }
    }

    /// Nothing can be shown behind an open dialog, and closing it could lose what was typed there.
    private func isFree() -> Bool {
        for backup in backups { backup.showing = nil }
        guard sheet == nil, !backups.contains(where: \.isEditing) else {
            let alert = NSAlert()
            alert.messageText = "Finish the open dialog first"
            alert.informativeText = "Then choose this again in Finder."
            alert.runModal()
            return false
        }
        return true
    }

    private static func describe(_ paths: [String]) -> String {
        paths.count == 1 ? "“\((paths[0] as NSString).lastPathComponent)” isn't" : "\(paths.count) items aren't"
    }

    /// The folder to include for this to be backed up. For a file that is the one it is in, because
    /// the settings only show folders. Nil when that would be the whole home folder, or more.
    private static func folder(for path: String) -> String? {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), path != "/" else { return nil }
        if isFolder.boolValue { return path }
        let parent = (path as NSString).deletingLastPathComponent, home = NSHomeDirectory()
        return parent == "/" || home == parent || home.hasPrefix(parent + "/") ? nil : parent
    }

    /// Says why these aren't in a backup, and offers to include them where that is possible.
    private func explain(_ paths: [String], _ title: String, restoring: Bool = false) -> Message {
        if backups.isEmpty { return Message(title: title, text: "There are no backups yet. Add one first.") }
        let left = paths.filter { path in !backups.contains { $0.config.coverage(of: path) == .included } }
        // Including its folder doesn't help a file that matches an exclusion.
        func helps(_ folders: [String], _ backup: BackupModel, _ paths: [String]) -> Bool {
            backup.config.including(folders).map { new in paths.allSatisfy { new.coverage(of: $0) == .included } } ?? false
        }
        let helped = left.filter { path in Self.folder(for: path).map { folder in backups.contains { helps([folder], $0, [path]) } } ?? false }
        let all = Set(helped.compactMap(Self.folder))
        let folders = all.filter { folder in !all.contains { folder.hasPrefix($0 + "/") } }.sorted()
        let able = folders.isEmpty ? [] : backups.filter { helps(folders, $0, helped) }
        var lines: [String] = []
        for path in paths.prefix(5) {
            let reasons = backups.compactMap { backup -> String? in
                switch backup.config.coverage(of: path) {
                case .included: "The next backup of “\(backup.name)” includes it."
                case .leftOut(let why): "In “\(backup.name)” it is left out: \(why)."
                case .outside: nil
                }
            }
            lines.append(OverviewTab.short(path) + "\n" + (reasons.isEmpty ? "None of the backups includes this." + (able.isEmpty ? " You can add its folder with Choose Folders." : "") : reasons.joined(separator: "\n")))
        }
        guard !able.isEmpty else { return Message(title: title, text: lines.joined(separator: "\n\n")) }
        let names = folders.map { "“\(($0 as NSString).lastPathComponent)”" }.formatted(.list(type: .and))
        lines.append("Do you want to include the \(folders.count == 1 ? "folder" : "folders") \(names), with everything in \(folders.count == 1 ? "it" : "them")\(restoring ? ", from now on" : "")?")
        return Message(title: title, text: lines.joined(separator: "\n\n"), choices: able.map { backup in
            .init(title: able.count == 1 ? "Include and Back Up" : "Include in “\(backup.name)”") { [weak self] in
                self?.selection = backup.name
                do { try backup.include(folders) } catch { self?.message = Message(title: "The folder wasn't included", text: "\(error)") }
            }
        })
    }
}
