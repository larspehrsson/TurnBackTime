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
            message = Message(title: "\(Self.describe(paths)) in a backup yet", text: explain(paths))
            return
        }
        let found = paths.compactMap { backup.repo.entry(for: $0) }
        selection = backup.name
        backup.reveal = found.map(\.path)
        if found.count == 1 && !found[0].isFolder { backup.showing = .init(path: found[0].path) }
        if found.count < paths.count {
            message = Message(title: "Not everything is in this backup", text: explain(paths.filter { backup.repo.entry(for: $0) == nil }))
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
        if !missing.isEmpty { message = Message(title: "\(Self.describe(missing)) backed up", text: explain(missing)) }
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

    private func explain(_ paths: [String]) -> String {
        if backups.isEmpty { return "There are no backups yet. Add one first." }
        var lines: [String] = []
        for path in paths.prefix(5) {
            let reasons = backups.compactMap { backup -> String? in
                switch backup.config.coverage(of: path) {
                case .included: "The next backup of “\(backup.name)” includes it."
                case .leftOut(let why): "In “\(backup.name)” it is left out: \(why)."
                case .outside: nil
                }
            }
            lines.append(OverviewTab.short(path) + "\n" + (reasons.isEmpty ? "None of the backups includes this folder. You can add it with Choose Folders." : reasons.joined(separator: "\n")))
        }
        return lines.joined(separator: "\n\n")
    }
}
