import SwiftUI
import TurnBackTimeCore

/// Above the bottom bar: what the backup is doing, and afterwards what it did.
struct DetailsPanel: View {
    @ObservedObject var backup: BackupModel

    var body: some View {
        if case .backup(let report) = backup.work {
            VStack(alignment: .leading, spacing: 0) {
                Text(report.current.map { OverviewTab.short($0) } ?? "Starting…").lineLimit(1).truncationMode(.middle)
                    .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.vertical, 7)
                Divider()
                if report.recent.isEmpty {
                    Text("Nothing new so far").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ChangesTable(backup: backup, changes: report.recent.reversed())
                }
            }
        } else if let last = backup.activity.first(where: { $0.run != nil }) {
            ChangesView(backup: backup, activity: last)
        } else {
            Text("After a backup, this shows what it did.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// What one backup did with every file.
struct ChangesView: View {
    @ObservedObject var backup: BackupModel
    var activity: Activity
    @State var list: ChangeList?
    @State private var kind: Change.Kind?
    @State private var order = [KeyPathComparator(\Change.path)]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Show", selection: $kind) {
                    Text("All").tag(Change.Kind?.none)
                    ForEach(kinds, id: \.self) { Text("\($0.title) (\(counted.count($0).formatted()))").tag(Optional($0)) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if let note { Text(note).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
            }
            .padding(.horizontal, 18).padding(.vertical, 6)
            Divider()
            if shown.isEmpty {
                Text(list == nil ? "Reading…" : "No files").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ChangesTable(backup: backup, changes: shown, order: $order)
            }
        }
        .task(id: activity.started) {
            guard let run = activity.run else { return }
            list = await backup.changes(in: run) ?? ChangeList()
        }
    }

    private var shown: [Change] { (list?.changes ?? []).filter { kind == nil || $0.kind == kind }.sorted(using: order) }

    /// Older versions didn't write down what was renamed, but the list knows.
    private var counted: Activity {
        var a = activity
        a.renamedFiles = a.renamedFiles ?? list?.counts[.renamed]
        return a
    }

    private var kinds: [Change.Kind] { Change.Kind.allCases.filter { $0 != .renamed || counted.count($0) > 0 } }

    private var note: String? {
        guard let list, let run = activity.run else { return nil }
        let known = list.counts.values.reduce(0, +)
        if Int64(known + list.counts[.renamed, default: 0]) < run.newFiles + run.changedFiles + run.removedFiles { return "Versions that aren't kept any more are left out" }
        return list.changes.count < known ? "Only the \(ChangeList.limit.formatted()) largest of a kind are listed" : nil
    }
}

private struct ChangesTable: View {
    var backup: BackupModel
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
        } primaryAction: { backup.reveal = paths($0) }
    }

    private func title(_ c: Change) -> Text {
        guard let old = c.former else { return Text(c.name) }
        return Text(c.name) + Text("  was \(old)").foregroundStyle(.secondary)
    }

    private func paths(_ ids: Set<Change.ID>) -> [String] { changes.filter { ids.contains($0.id) }.map(\.path) }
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
