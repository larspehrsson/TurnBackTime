import SwiftUI
import TurnBackTimeCore
import UniformTypeIdentifiers

struct RecoveryTab: View {
    @ObservedObject var backup: BackupModel
    @State private var moment = Moment.everything
    @State private var search = ""
    @State private var selected: [RecoveryNode] = []
    /// What went wrong in the window with all versions. Shown once that is closed.
    @State private var problem: Message?

    var body: some View {
        Group {
            if backup.runs.isEmpty && backup.others.isEmpty {
                ContentUnavailableView("Nothing to Recover Yet", systemImage: "clock.arrow.circlepath", description: Text("After the first backup, your files show up here."))
            } else {
                content
            }
        }
        .onAppear { backup.lookForNew() }
    }

    /// Files of another computer that can be newer on the drive.
    private var isOld: String? {
        guard let id = backup.viewing, let why = backup.whyOld, let name = backup.others.first(where: { $0.id == id })?.name else { return nil }
        let last = backup.browsedRuns.first.map { "is from \(Format.date($0.finished))" } ?? "isn't finished yet"
        return "\(why). The newest backup of \(name) that this Mac knows of \(last)."
    }

    private var content: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                if !backup.others.isEmpty {
                    menu("Computer:", showing: backup.others.first { $0.id == backup.viewing }?.name ?? "This Mac") {
                        Picker("Computer:", selection: $backup.viewing) {
                            Text("This Mac").tag(Int64?.none)
                            Divider()
                            ForEach(backup.others) { Text($0.name).tag(Int64?.some($0.id)) }
                        }
                        .labelsHidden()
                    }
                }
                TextField("Search for a file or folder", text: $search).textFieldStyle(.roundedBorder)
                    .overlay(alignment: .trailing) {
                        if !backup.others.isEmpty, backup.isHearing {
                            ProgressView().controlSize(.small).padding(.trailing, 5).help("Looking for new backups of the other computers")
                        }
                    }
                HStack(spacing: 6) {
                    menu("Show:", showing: title(moment)) { MomentMenu(runs: backup.browsedRuns, moment: $moment, title: title(moment)) }
                    stepButton("Older Backup", "chevron.left", to: Self.step(moment, 1, in: backup.browsedRuns))
                    stepButton("Newer Backup", "chevron.right", to: Self.step(moment, -1, in: backup.browsedRuns))
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            if let isOld {
                Label(isOld, systemImage: "clock.badge.exclamationmark").frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18).padding(.bottom, 11)
            }
            if backup.viewing == nil, let why = backup.noPlace {
                ContentUnavailableView("No Files of This Mac", systemImage: "clock.arrow.circlepath", description: Text("\(why). Choose another computer above to see its files."))
                    .frame(maxHeight: .infinity)
            } else {
                RecoveryTree(backup: backup, moment: moment, search: search.trimmingCharacters(in: .whitespaces), generation: backup.generation,
                             selected: $selected, reveal: backup.reveal, showVersions: { backup.showing = .init(path: $0.path) })
                    .id(backup.viewing)
            }
            Divider()
            HStack {
                Text(selection).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Recover To…") { recover(elsewhere: true) }
                if backup.viewing == nil { Button("Recover") { recover(elsewhere: false) } }
            }
            .disabled(selected.isEmpty || backup.isBusy)
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
        }
        .onChange(of: backup.reveal, initial: true) { _, paths in
            guard !paths.isEmpty else { return }
            moment = .everything
            search = ""
        }
        .onChange(of: backup.viewing) { moment = .everything; selected = []; backup.lookForNew() }
        .onChange(of: Dictionary(backup.browsedRuns.map { ($0.id, $0.started) }, uniquingKeysWith: { $1 })) { old, new in moment = Self.find(moment, old, in: new) }
        .onChange(of: backup.noPlace) { selected = [] }
        // The window can have been open for days.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in if backup.viewing != nil { backup.lookForNew() } }
        .sheet(item: $backup.showing, onDismiss: {
            guard let message = problem else { return }
            problem = nil
            DispatchQueue.main.async { backup.message = message }  // it is still closing
        }) { VersionsSheet(backup: backup, path: $0.path, problem: $problem) }
    }

    /// A backup made without the drive can get another number when it is copied, and another one the number that it had.
    static func find(_ moment: Moment, _ old: [Int64: Date], in new: [Int64: Date]) -> Moment {
        guard case .run(let id) = moment else { return moment }
        return new.first { $0.value == old[id] }.map { .run($0.key) } ?? .everything
    }

    private func title(_ moment: Moment) -> String {
        guard case .run(let id) = moment, let run = backup.browsedRuns.first(where: { $0.id == id }) else { return MomentMenu.everything }
        return "As it was \(Format.date(run.finished))"
    }

    /// A menu as wide as what it shows. The text sets the width and not the menu itself: in a window
    /// that opens at the size it had before, macOS measures the menu while it is still empty.
    private func menu(_ label: String, showing title: String, @ViewBuilder control: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text(label).fixedSize()
            Text(title).fixedSize().hidden().padding(.leading, 10).padding(.trailing, 26).padding(.vertical, 3)
                .overlay(content: control)
        }
    }

    /// The backup that is this many before the one that is shown. Everything comes after the newest one.
    static func step(_ moment: Moment, _ n: Int, in runs: [RunInfo]) -> Moment? {
        let all = [.everything] + runs.map { Moment.run($0.id) }
        guard let i = all.firstIndex(of: moment), all.indices.contains(i + n) else { return nil }
        return all[i + n]
    }

    private func stepButton(_ name: String, _ icon: String, to new: Moment?) -> some View {
        Button { if let new { moment = new } } label: { Label(name, systemImage: icon).labelStyle(.iconOnly) }
            .frame(width: 24)
            .disabled(new == nil)
            .help(new.map(title) ?? name)
    }

    private var selection: String {
        switch selected.count {
        case 0: return "Select what to recover. Right-click a file to see its versions."
        case 1: return selected[0].path
        default: return Format.count(selected.count, "item") + " selected"
        }
    }

    private func recover(elsewhere: Bool) { backup.restore(selected.map { $0.request(moment) }, elsewhere: elsewhere) }
}

/// Every version of one file.
struct VersionsSheet: View {
    @ObservedObject var backup: BackupModel
    var path: String
    var problem: Binding<Message?> = .constant(nil)
    @State private var versions: [VersionInfo] = []
    @State private var selected: Int64?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: (path as NSString).pathExtension) ?? .data)).resizable().frame(width: 32, height: 32)
                VStack(alignment: .leading) {
                    Text((path as NSString).lastPathComponent).font(.headline)
                    Text(OverviewTab.short((path as NSString).deletingLastPathComponent)).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            if isAway {
                HStack(alignment: .firstTextBaseline) {
                    Label(Self.explain(versions), systemImage: "wifi.exclamationmark").fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Look Again") { backup.checkDrive(again: true) }
                }
            }
            Table(versions, selection: $selected) {
                TableColumn("Modified") { v in cell(v, Format.date(v.modified)) }.width(min: 150)
                TableColumn("Size") { v in cell(v, Format.size(v.size)).monospacedDigit() }.width(80)
                TableColumn("Backed up") { v in cell(v, Format.date(v.backedUp)) }.width(min: 150)
                TableColumn("") { v in Text(state(v)).foregroundStyle(.secondary).help(state(v) == "Deleted" ? v.ended.map { "Deleted \(Format.dateInText($0))" } ?? "" : "") }.width(60)
                TableColumn("Kept on") { v in
                    Label(v.isOnThisMac ? "This Mac" : "Drive", systemImage: v.isOnThisMac ? "laptopcomputer" : "externaldrive")
                        .foregroundStyle(isAway && !v.isOnThisMac ? .secondary : .primary)
                }
                .width(90)
            }
            HStack {
                Button("Open a Copy") { act { backup.openCopy(of: path, version: $0) } }.disabled(!canRecover)
                if backup.canCompare(path) {
                    Button("Compare") { versions.first { $0.id == selected }.map { backup.compare(path, version: $0) } }  // stays open, for the next one
                        .disabled(!canRecover).help("Compare this version with the file that is on this Mac now")
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Recover To…") { act { backup.restore([.init(path: path, selection: .version($0))], elsewhere: true) } }.disabled(!canRecover)
                if backup.viewing == nil {
                    Button("Recover") { act { backup.restore([.init(path: path, selection: .version($0))], elsewhere: false) } }
                        .keyboardShortcut(.defaultAction).disabled(!canRecover)
                }
            }
        }
        .padding(18)
        .frame(width: 720, height: 440)
        .onAppear {
            load()
            selected = versions.first?.id
            backup.checkDrive()
        }
        .onChange(of: backup.generation) { load() }
        .onChange(of: backup.message?.id) {
            // The window behind this one can only show it when this one is gone.
            guard let message = backup.message, backup.showing != nil else { return }
            (problem.wrappedValue, backup.message) = (message, nil)
            dismiss()
        }
        .onChange(of: backup.askPassword != nil) { _, asks in if asks { dismiss() } }
        .onChange(of: backup.isAway) { _, away in
            // Start with one that can be recovered now.
            if away == true, !canRecover, let first = versions.first(where: \.isOnThisMac) { selected = first.id }
        }
    }

    private func load() {
        let before = versions.first { $0.id == selected }
        versions = (try? backup.browsed.versions(of: path)) ?? versions
        selected = before.flatMap { Self.find($0, in: versions) }
    }

    /// What was made without the drive can get another number when it is copied. A file has one version from a backup at most.
    static func find(_ old: VersionInfo, in new: [VersionInfo]) -> Int64? {
        new.first { $0.backedUp == old.backedUp }?.id
    }

    private var isAway: Bool { backup.isAway == true }

    private var canRecover: Bool {
        guard !backup.isBusy, let v = versions.first(where: { $0.id == selected }) else { return false }
        return !isAway || v.isOnThisMac
    }

    private func cell(_ v: VersionInfo, _ text: String) -> some View {
        Text(text).foregroundStyle(isAway && !v.isOnThisMac ? .secondary : .primary)
    }

    static func explain(_ versions: [VersionInfo]) -> String {
        let here = versions.filter(\.isOnThisMac).count, there = versions.count - here
        let start = "The backup drive isn't connected. "
        if here == 0 { return start + (there == 1 ? "The only version is on the drive." : "All \(there) versions are on the drive.") }
        if there == 0 { return start + (here == 1 ? "The only version is on this Mac and can be recovered now." : "All \(here) versions are on this Mac and can be recovered now.") }
        return start + "\(Format.count(here, "version")) can be recovered now. \(there) more \(there == 1 ? "is" : "are") on the drive."
    }

    private func state(_ v: VersionInfo) -> String { v.isCurrent ? "Current" : v.id == versions.first?.id ? "Deleted" : "" }

    /// Closes first, because results are shown on the window behind this one.
    private func act(_ action: @escaping (Int64) -> Void) {
        guard let selected else { return }
        dismiss()
        DispatchQueue.main.async { action(selected) }
    }
}
