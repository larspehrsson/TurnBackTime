import SwiftUI
import TurnBackTimeCore

struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                Section("This Mac") {
                    ForEach(model.backups) { backup in
                        SidebarRow(backup: backup).tag(backup.name).contextMenu { BackupMenu(backup: backup) }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 225, max: 320)
            .safeAreaInset(edge: .bottom) {
                Button { model.sheet = .add } label: { Label("Add Backup", systemImage: "plus") }
                    .buttonStyle(.borderless)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
        } detail: {
            if let backup = model.selected {
                BackupView(backup: backup).id(backup.name)
            } else {
                ContentUnavailableView {
                    Label("No Backups Yet", systemImage: "externaldrive.badge.plus")
                } description: {
                    Text("Choose the folders you care about and a place to keep them.")
                } actions: {
                    Button("Add Backup…") { model.sheet = .add }.buttonStyle(.borderedProminent)
                    Button("Use Existing Backup…") { model.sheet = .existing(nil) }
                }
            }
        }
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .add: AddBackupSheet()
            case .existing(let path): ExistingSheet(path: path)
            case .connect(let path, let login): ConnectSheet(path: path, login: login)
            }
        }
        .alert(model.message?.title ?? "", isPresented: Binding { model.message != nil } set: { if !$0 { model.message = nil } }, presenting: model.message) { message in
            // Later, because closing this clears the message, and the action can have a new one.
            ForEach(message.choices) { choice in Button(choice.title) { DispatchQueue.main.async(execute: choice.action) } }
            if message.choices.isEmpty { Button("OK") {} } else { Button("Not Now", role: .cancel) {} }
        } message: { Text($0.text) }
    }
}

private struct BackupMenu: View {
    @ObservedObject var backup: BackupModel
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Button("Back Up Now") { backup.backUp() }.disabled(backup.isBusy)
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: backup.config.destination)]) }
        Divider()
        Button("Delete Backup…", role: .destructive) { model.delete(backup) }.disabled(backup.isBusy)
    }
}

private struct SidebarRow: View {
    @ObservedObject var backup: BackupModel

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: backup.isEncrypted ? "lock.icloud.fill" : "externaldrive.fill").hidden().overlay {
                Image(nsImage: NSWorkspace.shared.icon(for: .folder)).resizable().scaledToFit().frame(width: 28, height: 28)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(backup.name).lineLimit(1)
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if backup.isBusy { ProgressView().controlSize(.small) } else if let last = backup.activity.first {
                StatusIcon(activity: last).help(last.error ?? (last.offline == true ? "The last backup is on this Mac, waiting for the drive" : "The last backup finished"))
            }
        }
        .padding(.vertical, 4)
    }

    private var status: String {
        if backup.isBusy { return "Working…" }
        return backup.lastSuccess.map { Format.date($0.finished) } ?? "Not backed up yet"
    }
}

/// Shape and color both tell what happened, for people who can't tell the colors apart.
struct StatusIcon: View {
    var activity: Activity

    var body: some View {
        if activity.cancelled {
            Image(systemName: "stop.circle.fill").foregroundStyle(.secondary)
        } else if activity.cause == .busy {
            Image(systemName: "hourglass").foregroundStyle(.orange)
        } else if activity.cause == .unreachable {
            Image(systemName: "wifi.exclamationmark").foregroundStyle(.orange)
        } else if activity.error != nil {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        } else if activity.offline == true {
            Image(systemName: "laptopcomputer").foregroundStyle(.orange)
        } else if !activity.warnings.isEmpty {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        } else {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        }
    }
}

struct BackupView: View {
    enum Tab: String, CaseIterable {
        case backup = "Backup", recovery = "Recovery", log = "Log"
        var icon: String {
            switch self {
            case .backup: "externaldrive"
            case .recovery: "clock.arrow.circlepath"
            case .log: "list.bullet"
            }
        }
    }

    @ObservedObject var backup: BackupModel
    @AppStorage("tab") private var tab = Tab.backup
    @AppStorage("details") private var details = false
    @State private var asking = false

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch tab {
                case .backup: OverviewTab(backup: backup)
                case .recovery: RecoveryTab(backup: backup)
                case .log: LogTab(backup: backup)
                }
            }
            // Takes all the room, also when there is little to show, so the bar stays at the bottom.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if details {
                Divider()
                DetailsPanel(backup: backup).frame(height: 230)
            }
            Divider()
            BottomBar(backup: backup, details: $details)
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                TabPicker(tab: $tab)
            }
        }
        .onChange(of: backup.reveal, initial: true) { _, paths in if !paths.isEmpty { tab = .recovery } }
        .alert(item: $backup.message) { Alert(title: Text($0.title), message: Text($0.text)) }
        .sheet(isPresented: Binding(get: { backup.askPassword != nil }, set: { if !$0 { backup.askPassword = nil } })) {
            PasswordSheet(backup: backup)
        }
    }
}

/// The tabs, each with its icon. From AppKit, because SwiftUI's own control leaves the icons out.
struct TabPicker: NSViewRepresentable {
    @Binding var tab: BackupView.Tab

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let tabs = BackupView.Tab.allCases
        let control = NSSegmentedControl(labels: tabs.map(\.rawValue), trackingMode: .selectOne, target: context.coordinator, action: #selector(Coordinator.chosen))
        for (i, tab) in tabs.enumerated() { control.setImage(NSImage(systemSymbolName: tab.icon, accessibilityDescription: nil), forSegment: i) }
        control.setAccessibilityLabel("View")
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        control.selectedSegment = BackupView.Tab.allCases.firstIndex(of: tab) ?? 0
    }

    final class Coordinator: NSObject {
        var parent: TabPicker
        init(_ parent: TabPicker) { self.parent = parent }
        @objc func chosen(_ control: NSSegmentedControl) { parent.tab = BackupView.Tab.allCases[control.selectedSegment] }
    }
}

/// One line, the longest of these that fits.
struct FittingText: View {
    var texts: [String]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(texts.indices, id: \.self) { Text(texts[$0]).monospacedDigit().lineLimit(1) }  // two can be the same
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What is happening now, and the button to start or stop.
struct BottomBar: View {
    @ObservedObject var backup: BackupModel
    @Binding var details: Bool

    var body: some View {
        HStack(spacing: 12) {
            if let work = backup.work {
                ProgressView().controlSize(.small)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    FittingText(texts: describe(work))
                }
                .layoutPriority(1)
            } else {
                TimelineView(.periodic(from: .now, by: 60)) { _ in
                    if let late = backup.lateness() {
                        Label(late, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).lineLimit(1)
                    } else if let last = backup.lastSuccess {
                        Text("Last backup: \(Format.date(last.finished))" + (last.offline == true ? ", on this Mac until the drive is back" : "")).foregroundStyle(.secondary)
                    } else {
                        Text("Not backed up yet").foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            Button(details ? "Hide Details" : "Show Details") { details.toggle() }.buttonStyle(.link).fixedSize()
            Group {
                if backup.canStop {
                    Button(backup.stopping ? "Stopping…" : "Stop") { backup.stopBackup() }.disabled(backup.stopping)
                } else {
                    Button("Back Up Now") { backup.backUp() }.buttonStyle(.borderedProminent).disabled(backup.isBusy)
                }
            }
            .fixedSize()  // or the text, which goes first, leaves no room for what it says
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
    }

    private func describe(_ work: BackupModel.Work) -> [String] {
        let time = Format.duration(max(1, Date().timeIntervalSince(backup.workStarted)))
        switch work {
        case .backup(let r) where r.filesSeen == 0 && r.toCopy > 0:
            return ["Copying what waited on this Mac to the drive: \(Format.size(r.copied)) of \(Format.size(r.toCopy)), \(time)"]
        case .backup(let r):
            let parts = Format.progress(r) + [time]
            return ["Backing up\(r.offline ? " to this Mac" : ""): " + parts.joined(separator: ", "), "Backing up: " + parts.suffix(2).joined(separator: ", ")]
        case .restore(let r): return ["Restoring: \(Format.count(r.restored, "file")), \(Format.size(r.bytes)), \(time)"]
        case .cleanup: return ["Cleaning up, \(time)"]
        case .delete: return ["Deleting, \(time)"]
        }
    }
}

struct PasswordSheet: View {
    @ObservedObject var backup: BackupModel
    @State private var password = ""
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        Form {
            Section {
                SecureField("Password", text: $password)
                if let problem { Text(problem).foregroundStyle(.red) }
            } header: {
                Text("“\(backup.name)” is encrypted")
            } footer: {
                Text("Its key can't be read from the Keychain. After you enter the password, the key is saved there again.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420, height: 220)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { backup.askPassword = nil } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Unlock") {
                    busy = true
                    backup.enterPassword(password) { error in
                        busy = false
                        problem = error.map { "\($0)" }
                        if error == nil {
                            let retry = backup.askPassword
                            backup.askPassword = nil
                            retry?()
                        }
                    }
                }
                .disabled(password.isEmpty || busy)
            }
        }
    }
}
