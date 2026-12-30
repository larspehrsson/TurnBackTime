import SwiftUI
import TurnBackTimeCore

/// Above the bottom bar: what the backup is doing, and afterwards what it did.
struct DetailsPanel: View {
    @ObservedObject var backup: BackupModel
    @State private var tab: ChangesView.Tab?

    var body: some View {
        if case .backup(let report) = backup.work {
            VStack(alignment: .leading, spacing: 0) {
                Text(report.current.map { OverviewTab.short($0) } ?? "Starting…").lineLimit(1).truncationMode(.middle)
                    .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.vertical, 7)
                Divider()
                if report.recent.isEmpty {
                    Text("Nothing new so far").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ChangesTable(backup: backup, config: backup.config, changes: report.recent.reversed())
                }
            }
        } else if let last = backup.activity.first(where: { $0.run != nil }) {
            let initial = ChangesView.defaultTab(for: last)
            ChangesView(backup: backup, activity: last, tab: Binding(get: { tab ?? initial }, set: { tab = $0 }))
                .onChange(of: last.started) { tab = nil }
        } else {
            Text("After a backup, this shows what it did.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// What one backup did with every file, and what went wrong.
struct ChangesView: View {
    enum Tab: Hashable { case all, only(Change.Kind), failed }

    static func defaultTab(for activity: Activity) -> Tab {
        Failure.sorted(from: activity.warnings).failures.isEmpty ? .all : .failed
    }

    @ObservedObject var backup: BackupModel
    var activity: Activity
    @Binding var tab: Tab
    @State var list: ChangeList?
    @State private var order = [KeyPathComparator(\Change.path)]

    var body: some View {
        let failures = Failure.sorted(from: activity.warnings).failures
        let tabs = tabs(failures), tab = tabs.contains(tab) ? tab : tabs[0]
        VStack(spacing: 0) {
            HStack {
                let picker = Picker("Show", selection: Binding(get: { tab }, set: { self.tab = $0 })) {
                    ForEach(tabs, id: \.self) { Text(title($0, failures)) }
                }
                .labelsHidden().fixedSize()
                // Large numbers don't fit next to each other in a small window.
                ViewThatFits(in: .horizontal) {
                    picker.pickerStyle(.segmented)
                    picker.pickerStyle(.menu)
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                if tab == .failed {
                    if activity.warnings.count >= Activity.mostWarnings {
                        Text("There can be more").font(.callout).foregroundStyle(.secondary).lineLimit(1).help("The log keeps the first \(Activity.mostWarnings) warnings of a backup")
                    }
                } else if let note { Text(note).font(.callout).foregroundStyle(.secondary).lineLimit(1).help(note) }
            }
            .padding(.horizontal, 18).padding(.vertical, 6)
            Divider()
            if tab == .failed {
                FailuresTable(backup: backup, failures: failures, leftOut: backup.config.leftOut(of: failures))
            } else {
                let shown = shown(tab)
                if shown.isEmpty {
                    Text(list == nil ? "Reading…" : "No files").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ChangesTable(backup: backup, config: backup.config, changes: shown, order: $order)
                }
            }
        }
        .task(id: activity.started) {
            guard let run = activity.run else { return }
            list = await backup.changes(in: run) ?? ChangeList()
        }
    }

    private func shown(_ tab: Tab) -> [Change] { (list?.changes ?? []).filter { tab == .all || tab == .only($0.kind) }.sorted(using: order) }

    /// Older versions didn't write down what was renamed, but the list knows.
    private var counted: Activity {
        var a = activity
        a.renamedFiles = a.renamedFiles ?? list?.counts[.renamed]
        return a
    }

    /// Never empty. A backup that didn't finish has no list of what it did.
    private func tabs(_ failures: [Failure]) -> [Tab] {
        let kinds = Change.Kind.allCases.filter { $0 != .renamed || counted.count($0) > 0 }
        let done = activity.run == nil ? [] : [.all] + kinds.map(Tab.only)
        return done + (failures.isEmpty && !done.isEmpty ? [] : [.failed])
    }

    private func title(_ tab: Tab, _ failures: [Failure]) -> String {
        switch tab {
        case .all: "All"
        case .only(let kind): "\(kind.title) (\(counted.count(kind).formatted()))"
        case .failed: "Failed (\(failures.count.formatted()))"
        }
    }

    private var note: String? {
        guard let list, let run = activity.run else { return nil }
        let known = list.counts.values.reduce(0, +)
        if Int64(known + list.counts[.renamed, default: 0]) < run.newFiles + run.changedFiles + run.removedFiles { return "Versions that aren't kept any more are left out" }
        return list.changes.count < known ? "Only the \(ChangeList.limit.formatted()) largest of a kind are listed" : nil
    }
}

private struct ChangesTable: View {
    var backup: BackupModel
    /// Those of now, so that the list shows it when something gets excluded.
    var config: BackupConfig
    var changes: [Change]
    /// Nil while a backup runs: the latest is at the top then.
    var order: Binding<[KeyPathComparator<Change>]>?
    @State private var selected: Set<Change.ID> = []

    var body: some View {
        Table(changes, selection: $selected, sortOrder: order ?? .constant([])) {
            TableColumn("Name", value: \.name) { c in
                Label { title(c).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: c.kind.symbol).foregroundStyle(c.kind.color) }
                    .help(c.explanation)
            }
            .width(min: 120, ideal: 200)
            TableColumn("Folder", value: \.path) { c in
                Text(OverviewTab.short(c.folder)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(c.path)
            }
            .width(min: 120, ideal: 240)
            TableColumn("Size", value: \.bytes) { c in
                Text(c.size.map { Format.size($0) } ?? "").monospacedDigit().foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(80)
        }
        .contextMenu(forSelectionType: Change.ID.self) { ids in
            let paths = paths(ids)
            Button("Show in Recovery") { backup.reveal = paths }.disabled(paths.isEmpty)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) }) }
                .disabled(!paths.contains { FileManager.default.fileExists(atPath: $0) })
            ExcludeButtons(menu: ExcludeMenu(changes.filter { ids.contains($0.id) }, backup), backup: backup)
        } primaryAction: { backup.reveal = paths($0) }
    }

    private func title(_ c: Change) -> Text {
        let notes = [c.former.map { "was \($0)" }, c.kind != .deleted && !config.leftOut(of: [(c.path, false)]).isEmpty ? "excluded now" : nil].compactMap { $0 }
        return notes.isEmpty ? Text(c.name) : Text(c.name) + Text("  " + notes.joined(separator: ", ")).foregroundStyle(.secondary)
    }

    private func paths(_ ids: Set<Change.ID>) -> [String] { changes.filter { ids.contains($0.id) }.map(\.path) }
}

/// What a backup couldn't read, or not well, and why.
private struct FailuresTable: View {
    var backup: BackupModel
    var failures: [Failure]
    /// By the settings of now, which can be newer than this backup.
    var leftOut: Set<Failure.ID>
    @State private var order = [KeyPathComparator(\Failure.path)]
    @State private var selected: Set<Failure.ID> = []

    var body: some View {
        Table(failures.sorted(using: order), selection: $selected, sortOrder: $order) {
            TableColumn("Name", value: \.name) { f in
                Label { Text(f.name).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: f.isFolder ? "folder.fill" : "doc.fill").foregroundStyle(leftOut.contains(f.id) ? Color.secondary : .orange) }
                    .help(f.isFolder ? "Folder" : "File")
            }
            .width(min: 120, ideal: 160)
            TableColumn("Folder", value: \.path) { f in
                Text(OverviewTab.short(f.folder)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(f.path)
            }
            .width(min: 120, ideal: 170)
            TableColumn("Why", value: \.reason) { f in
                let isOut = leftOut.contains(f.id)
                Text(isOut ? "Excluded now" : f.reason).foregroundStyle(.secondary).lineLimit(1).help(isOut ? "\(f.reason). The next backup leaves it out" : f.explanation)
            }
            .width(min: 80, ideal: 165)
        }
        .contextMenu(forSelectionType: Failure.ID.self) { paths in
            Button("Show in Finder") { show(paths) }.disabled(paths.isEmpty)
            ExcludeButtons(menu: ExcludeMenu(failures.filter { paths.contains($0.id) }, backup), backup: backup)
        } primaryAction: { show($0) }
    }

    /// Finder can show where it is, even when nobody can look into it.
    private func show(_ paths: Set<Failure.ID>) { NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) }) }
}

/// What a right-click on files offers to exclude.
@MainActor struct ExcludeMenu {
    var items: [String] = []
    /// That all of them are in, the nearest first.
    var folders: [String] = []
    var isOne = true

    init(_ failures: [Failure], _ backup: BackupModel) { self.init(failures.map { ($0.path, $0.isFolder) }, around: failures.map(\.path), backup) }

    /// What was deleted isn't there to exclude, but the folder it was in can be.
    init(_ changes: [Change], _ backup: BackupModel) { self.init(changes.filter { $0.kind != .deleted }.map { ($0.path, false) }, around: changes.map(\.path), backup) }

    private init(_ items: [(path: String, isFolder: Bool)], around paths: [String], _ backup: BackupModel) {
        guard backup.viewing == nil else { return }
        self.items = backup.config.excludable(items)
        folders = backup.config.excludableFolders(around: paths)
        isOne = paths.count == 1
    }
}

private struct ExcludeButtons: View {
    var menu: ExcludeMenu
    var backup: BackupModel

    var body: some View {
        if !menu.items.isEmpty || !menu.folders.isEmpty { Divider() }
        if !menu.items.isEmpty { Button("Exclude from Backup") { backup.untick(menu.items) } }
        if !menu.folders.isEmpty {
            Menu(menu.isOne ? "Exclude the Folder It's In" : "Exclude the Folder They're In") {
                ForEach(menu.folders, id: \.self) { folder in Button(OverviewTab.short(folder)) { backup.untick([folder]) } }
            }
        }
    }
}

extension Failure {
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
}

extension Change {
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
    var bytes: Int64 { size ?? 0 }

    /// What it was called before, with as many of its folders as it takes to see the difference.
    var former: String? {
        guard let from else { return nil }
        let old = (from as NSString).pathComponents, new = (path as NSString).pathComponents
        var common = 0
        while common < min(old.count, new.count) - 1, old[common] == new[common] { common += 1 }
        // Moved into a folder next to it: only its name, which is still the same, would say nothing.
        if common == old.count - 1, old.last == new.last, common > 1 { common -= 1 }
        return old[common...].joined(separator: "/")
    }

    var explanation: String {
        guard let from else { return kind.title }
        return ((from as NSString).lastPathComponent == name ? "Moved from " : "Renamed from ") + OverviewTab.short(from)
    }
}

extension Change.Kind {
    var title: String {
        switch self {
        case .new: "New"
        case .changed: "Changed"
        case .renamed: "Renamed"
        case .deleted: "Deleted"
        }
    }

    /// Shape and color both tell which it is.
    var symbol: String {
        switch self {
        case .new: "plus.circle.fill"
        case .changed: "pencil.circle.fill"
        case .renamed: "arrow.right.circle.fill"
        case .deleted: "minus.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .new: .green
        case .changed: .blue
        case .renamed: .purple
        case .deleted: .red
        }
    }
}
