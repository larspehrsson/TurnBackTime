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
        } else if let run = backup.activity.first(where: { $0.run != nil })?.run {
            ChangesView(backup: backup, run: run)
        } else {
            Text("After a backup, this shows what it did.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// What one backup did with every file.
struct ChangesView: View {
    @ObservedObject var backup: BackupModel
    var run: RunInfo
    @State var list: ChangeList?
    @State private var kind: Change.Kind?
    @State private var order = [KeyPathComparator(\Change.path)]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Show", selection: $kind) {
                    Text("All").tag(Change.Kind?.none)
                    ForEach(Change.Kind.allCases, id: \.self) { Text("\($0.title) (\(count($0).formatted()))").tag(Optional($0)) }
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
        .task(id: run.started) { list = await backup.changes(in: run) ?? ChangeList() }
    }

    private var shown: [Change] { (list?.changes ?? []).filter { kind == nil || $0.kind == kind }.sorted(using: order) }

    private func count(_ kind: Change.Kind) -> Int64 {
        switch kind {
        case .new: run.newFiles
        case .changed: run.changedFiles
        case .deleted: run.removedFiles
        }
    }

    private var note: String? {
        guard let list else { return nil }
        let known = list.counts.values.reduce(0, +)
        if Int64(known) < run.newFiles + run.changedFiles + run.removedFiles { return "Versions that aren't kept any more are left out" }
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
                Label { Text(c.name).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: c.kind.symbol).foregroundStyle(c.kind.color) }
                    .help(c.kind.title)
            }
            .width(min: 120, ideal: 200)
            TableColumn("Folder", value: \.path) { c in
                Text(OverviewTab.short((c.path as NSString).deletingLastPathComponent)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(c.path)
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

    private func paths(_ ids: Set<Change.ID>) -> [String] { changes.filter { ids.contains($0.id) }.map(\.path) }
}

private extension Change {
    var name: String { (path as NSString).lastPathComponent }
    var bytes: Int64 { size ?? 0 }
}

private extension Change.Kind {
    var title: String {
        switch self {
        case .new: "New"
        case .changed: "Changed"
        case .deleted: "Deleted"
        }
    }

    /// Shape and color both tell which it is.
    var symbol: String {
        switch self {
        case .new: "plus.circle.fill"
        case .changed: "pencil.circle.fill"
        case .deleted: "minus.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .new: .green
        case .changed: .blue
        case .deleted: .red
        }
    }
}
