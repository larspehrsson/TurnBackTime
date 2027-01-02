import SwiftUI
import TurnBackTimeCore

struct OverviewTab: View {
    @ObservedObject var backup: BackupModel
    @EnvironmentObject private var model: AppModel
    @State private var editing: SettingsSheet.Page?
    @State private var sizes: [Int64: Int64]?
    @State private var measured = 0
    @State private var usage: Repository.Usage?
    @State private var lines: [WhatList.Line] = []
    @State var open = WhatList.Open()

    var body: some View {
        Form {
            if backup.config.needsAgent(isShared: !backup.others.isEmpty), model.blocked != Blocked() { BlockedSection(blocked: model.blocked, hasSchedule: backup.config.hasSchedule) }
            Section {
                WhatList(lines: lines, open: $open)
                LabeledContent("Symbolic links", value: backup.config.followLinks ? "Followed" : "Not followed")
                Button("Choose Folders…") { editing = .folders }
            } header: {
                HStack {
                    Text("What")
                    Spacer()
                    if sizes != nil { Text(Format.size(lines.filter { $0.depth == 0 }.reduce(0) { $0 + ($1.size ?? 0) })).foregroundStyle(.secondary).monospacedDigit() }
                }
            }
            Section("When") {
                LabeledContent("Schedule") { Text(backup.config.schedule.map(SchedulePage.describe) ?? "Only when you start it") }
                if let next = backup.config.schedule?.next(after: Date()) {
                    LabeledContent("Next backup", value: Format.date(next))
                }
                Button("Schedule…") { editing = .schedule }
            }
            Section("Where") {
                LabeledContent("Stored in") { Text(backup.config.destination).textSelection(.enabled) }
                LabeledContent("Encryption") {
                    Label(backup.isEncrypted ? "Encrypted" : "Not encrypted", systemImage: backup.isEncrypted ? "lock.fill" : "lock.open")
                }
                ForEach(backup.others, id: \.id) { c in LabeledContent(c.id == backup.others[0].id ? "Shared with" : "") { other(c) } }
                if let s = backup.summary, s.waiting > 0 {
                    LabeledContent("Waiting on this Mac") {
                        Label(Format.size(s.waiting) + (s.waitingSince.map { ", since \(Format.dateInText($0))" } ?? ""), systemImage: "laptopcomputer")
                    }
                    if backup.share != nil, !backup.hasLogin {
                        Text("TurnBackTime can't connect to the drive by itself, because no login is saved. Connect to it in Finder, or save a login under “Connection…”.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let last = backup.activity.first, let n = last.waitingFiles {
                    LabeledContent("Not backed up yet", value: "\(Format.count(n, "file")), because \(last.whyNoRoom(backup.config))")
                }
                LabeledContent("Without the drive", value: backup.config.offline ? "Backs up to this Mac, up to \(backup.config.offlineLimit) GB" : "Waits for the drive")
                if backup.share != nil {
                    LabeledContent("Network login", value: backup.hasLogin ? "In the Keychain" : "Not saved")
                }
                Button("Connection…") { editing = .connection }
            }
            if let s = backup.summary, s.lastCompleteRun != nil {
                Section("Contents") {
                    if backup.others.isEmpty {
                        LabeledContent("Files", value: "\(s.files.formatted()) (\(Format.size(s.bytes)))")
                        LabeledContent("Versions", value: s.versions.formatted())
                        LabeledContent("Space used", value: Format.size(s.stored))
                    } else {
                        UsageTable(computers: backup.others, usage: usage, stored: s.stored)
                    }
                }
            }
            Section("Options") {
                LabeledContent("Left out", value: leftOut)
                LabeledContent("Old versions", value: "Newest \(backup.config.keepVersions), and all from the last \(Format.count(backup.config.keepDays, "day"))")
                LabeledContent("Cleanup") { Text(backup.config.cleanupSchedule.map(SchedulePage.describe) ?? "Only when you start it") }
                Button("Options…") { editing = .exclusions }
            }
            Section {
                Button(backup.others.isEmpty ? "Delete Backup…" : "Delete This Mac's Files…", role: .destructive) { model.delete(backup) }.disabled(backup.isBusy)
            }
        }
        .formStyle(.grouped)
        .onChange(of: backup.generation, initial: true) { backup.folderSizes(at: .everything) { (sizes, measured) = ($0, measured + 1) } }
        .onChange(of: backup.generation, initial: true) { if !backup.others.isEmpty { backup.findUsage { usage = $0 } } }
        .onChange(of: WhatList.Input(measured: measured, generation: backup.generation, sources: backup.config.sources, left: backup.config.excludedPaths, open: open), initial: true) {
            lines = WhatList.lines(backup, sizes, open)
        }
        .sheet(item: $editing) { SettingsSheet(backup: backup, page: $0) }
    }

    private func other(_ c: Computer) -> some View {
        HStack(spacing: 5) {
            if backup.lateOthers.contains(c.id) { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            Text(c.name + (backup.othersLastRun[c.id].map { ", last backup \(Format.dateInText($0))" } ?? ", no backup yet"))
        }
        .help("As of this Mac's own last backup")
    }

    private var leftOut: String {
        let c = backup.config
        let kinds = (c.skipRegenerable ? ["folders that can be recreated"] : []) + (c.useGitignore ? ["folders that git ignores"] : [])
        let all = (kinds + [(kinds.isEmpty ? "" : "and ") + Format.count(c.exclude.count, "pattern")]).joined(separator: ", ")
        return all.prefix(1).uppercased() + all.dropFirst()
    }

    static func short(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
}

/// What every computer has in a backup that they share, and what they have in common.
struct UsageTable: View {
    var computers: [Computer]
    /// Nil until it is known.
    var usage: Repository.Usage?
    var stored: Int64

    var body: some View {
        Grid(alignment: .trailing, horizontalSpacing: 20, verticalSpacing: 9) {
            GridRow {
                Text("").gridColumnAlignment(.leading)
                Text("Files")
                Text("Size").help("Of the files as they are now, without old versions")
                Text("Versions")
                Text("Space used").help("In the backup, with all versions")
            }
            .foregroundStyle(.secondary)
            row("This Mac", usage?.mine).help(Self.own)
            ForEach(computers) { c in row(c.name, usage?.others[c.id]).help(Self.own) }
            GridRow {
                name("Shared between computers").gridCellColumns(4)
                Text(usage.map { Format.size($0.shared) } ?? "–")
            }
            .help("Contents that more than one computer has. They are stored once")
            Divider()
            row("All computers", usage?.total, stored: stored)
        }
        .monospacedDigit()
    }

    private static let own = "The space is for what no other computer has"

    private func name(_ text: String) -> some View { Text(text).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading) }

    private func row(_ title: String, _ part: Repository.Usage.Part?, stored: Int64? = nil) -> some View {
        GridRow {
            name(title)
            Text(part?.files.formatted() ?? "–")
            Text(part.map { Format.size($0.bytes) } ?? "–")
            Text(part?.versions.formatted() ?? "–")
            Text((stored ?? part?.stored).map(Format.size) ?? "–")
        }
    }
}

struct SettingsSheet: View {
    enum Page: String, CaseIterable, Identifiable {
        case folders = "Folders", schedule = "Schedule", exclusions = "Exclusions", cleanup = "Cleanup", connection = "Connection", encryption = "Encryption"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .folders: "folder"
            case .schedule: "calendar"
            case .exclusions: "line.3.horizontal.decrease.circle"
            case .cleanup: "clock.arrow.circlepath"
            case .connection: "network"
            case .encryption: "lock"
            }
        }
    }

    @ObservedObject var backup: BackupModel
    @EnvironmentObject private var model: AppModel
    @State private var page: Page?
    @State private var config: BackupConfig
    @State private var folders: FolderSelection
    @State private var patterns: String
    @State private var problem: String?
    /// To open with. Without it, SwiftUI makes room for the longest text on one line.
    @State private var size = ResizableSheet.size(saved: UserDefaults.standard.string(forKey: ResizableSheet.key), screen: NSScreen.main?.visibleFrame.size)
    @Environment(\.dismiss) private var dismiss

    init(backup: BackupModel, page: Page) {
        self.backup = backup
        _page = State(initialValue: page)
        _config = State(initialValue: backup.config)
        _folders = State(initialValue: FolderSelection(included: backup.config.sources, excluded: backup.config.excludedPaths))
        _patterns = State(initialValue: backup.config.exclude.joined(separator: "\n"))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                List(Page.allCases, selection: $page) { p in Label(p.rawValue, systemImage: p.icon).tag(p) }
                    .listStyle(.sidebar)
                    .frame(width: 180)
                Divider()
                Group {
                    switch page ?? .folders {
                    case .folders: FolderPicker(selection: $folders, followLinks: $config.followLinks, config: rules).padding(16)
                    case .schedule: SchedulePage(config: $config, isShared: !backup.others.isEmpty)
                    case .exclusions: ExclusionsPage(config: $config, patterns: $patterns, folders: $folders)
                    case .cleanup: CleanupPage(backup: backup, config: $config)
                    case .connection: ConnectionPage(backup: backup, config: $config)
                    case .encryption: EncryptionPage(backup: backup)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            Divider()
            HStack {
                if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).lineLimit(2) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("OK") { save() }.keyboardShortcut(.defaultAction).disabled(backup.isBusy)
            }
            .padding(14)
        }
        .frame(minWidth: ResizableSheet.minimum.width, idealWidth: size.width, maxWidth: .infinity,
               minHeight: ResizableSheet.minimum.height, idealHeight: size.height, maxHeight: .infinity)
        .background(ResizableSheet())
        .onAppear { backup.isEditing = true }
        .onDisappear { backup.isEditing = false }
    }

    /// With the exclusions as they are on the other page now.
    private var rules: BackupConfig {
        var rules = config
        rules.exclude = patterns.split(separator: "\n").map(String.init)
        return rules
    }

    private func save() {
        var new = config
        new.sources = folders.included.sorted()
        new.excludedPaths = folders.excluded.sorted()
        new.exclude = patterns.split(separator: "\n").map(String.init)
        // A new schedule starts from now. Times that have passed weren't missed.
        if new.schedule != backup.config.schedule { new.schedule?.since = Date() }
        if new.cleanupSchedule != backup.config.cleanupSchedule { new.cleanupSchedule?.since = Date() }
        do {
            try backup.save(new)
            model.updateAgent()
            dismiss()
        } catch { problem = "\(error)" }
    }
}

/// SwiftUI has no sheet that the user can resize. This also remembers the size that it was given.
struct ResizableSheet: NSViewRepresentable {
    static let minimum = NSSize(width: 720, height: 520), key = "settingsSize"

    func makeNSView(context: Context) -> NSView { Finder() }
    func updateNSView(_ view: NSView, context: Context) {}

    /// The size to open with. What was saved can be from a larger screen.
    static func size(saved: String?, screen: NSSize?) -> NSSize {
        let size = saved.map(NSSizeFromString) ?? minimum, screen = screen ?? minimum
        return NSSize(width: max(minimum.width, min(size.width, screen.width)), height: max(minimum.height, min(size.height, screen.height)))
    }

    private final class Finder: NSView {
        override func viewDidMoveToWindow() {
            guard let window else { return }
            window.styleMask.insert(.resizable)
            NotificationCenter.default.addObserver(self, selector: #selector(resizes), name: NSWindow.willStartLiveResizeNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSWindow.didEndLiveResizeNotification, object: window)
        }

        /// Not when it opens: SwiftUI takes the minimum away again then.
        @objc private func resizes() { window?.contentMinSize = minimum }

        @objc private func resized() {
            guard let window else { return }
            UserDefaults.standard.set(NSStringFromSize(window.contentRect(forFrameRect: window.frame).size), forKey: key)
        }
    }
}

/// Looks like the other pages, but isn't a form: that scrolls, and the patterns do too.
struct ExclusionsPage: View {
    @Binding var config: BackupConfig
    @Binding var patterns: String
    /// With what is unticked, also single files. Those aren't on the page with the folders.
    @Binding var folders: FolderSelection
    @State var showsPaths = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            toggle("Leave out folders that can be recreated", $config.skipRegenerable)
            note("Such as node_modules, vendor, target and build, but only next to a project file that can recreate them, like package.json or Cargo.toml.")
            toggle("Leave out folders that git ignores", $config.useGitignore).padding(.top, 6)
            note("What a .gitignore file names, such as build output. Single files stay in the backup, and so does every git repository, wherever it is. A pattern like !/data/ keeps a folder.")
            HStack {
                Picker("Show", selection: $showsPaths) {
                    Text("Patterns").tag(false)
                    Text("Files and Folders (\(folders.excluded.count.formatted()))").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if !showsPaths {
                    Button("Add Developer Folders") { patterns = DeveloperFolders.adding(to: lines).joined(separator: "\n") }
                        .disabled(DeveloperFolders.adding(to: lines) == lines)
                        .help("Build output, downloaded packages and editor files of Visual Studio, Go, Swift, Node and Python")
                }
            }
            .padding(.top, 14)
            if showsPaths {
                paths.background(box).frame(maxHeight: .infinity)
                note("What you unticked under Folders, or excluded in Recovery or the Log. The next backup includes it again when you take it off this list.")
            } else {
                TextEditor(text: $patterns)
                    .font(.body.monospaced())
                    .scrollContentBackground(.hidden)
                    .padding(.vertical, 8)
                    .padding(.leading, 5)
                    .background(box)
                    .frame(maxHeight: .infinity)
                note("One per line, with the rules of .gitignore: *.log, cache/, /only-at-the-top, !keep-this.log")
                note("Developer folders are matched by name, wherever they are. Remove a line to keep those folders.")
            }
        }
        .padding(20)
    }

    @ViewBuilder private var paths: some View {
        if folders.excluded.isEmpty {
            Text("Nothing").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(folders.excluded.sorted(), id: \.self) { path in
                HStack(spacing: 6) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: 16, height: 16)
                    Text(OverviewTab.short(path)).lineLimit(1).truncationMode(.middle).help(path)
                    Spacer(minLength: 8)
                    Button("Include Again") { folders.stopLeavingOut(path) }.buttonStyle(.link).fixedSize()
                }
            }
            .scrollContentBackground(.hidden)
        }
    }

    private func toggle(_ title: String, _ isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Toggle(title, isOn: isOn).toggleStyle(.switch).controlSize(.mini).labelsHidden()
        }
        .padding(10)
        .background(box)
    }

    private var box: some View { RoundedRectangle(cornerRadius: 10).fill(.quinary.opacity(0.6)) }

    private func note(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 10)
    }

    private var lines: [String] { patterns.split(separator: "\n").map(String.init) }
}

private struct CleanupPage: View {
    @ObservedObject var backup: BackupModel
    @Binding var config: BackupConfig
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private var kind: Binding<Schedule.Kind?> {
        Binding(get: { config.cleanupSchedule?.kind }, set: { new in
            guard let new else { config.cleanupSchedule = nil; return }
            var s = config.cleanupSchedule ?? Schedule()
            s.kind = new
            config.cleanupSchedule = s
        })
    }

    private var explanation: String {
        var parts: [String] = []
        if config.cleanupSchedule == nil { parts.append("Old versions are only deleted when you clean up.") } else {
            parts.append("Old versions are deleted without asking, also when TurnBackTime isn't open. This waits until the last backup is complete and on the drive. The Log shows what was deleted.")
        }
        if !backup.others.isEmpty { parts.append("Cleaning up includes the files of the other computers, by their own settings.") }
        return parts.joined(separator: " ")
    }

    var body: some View {
        Form {
            if config.cleanupSchedule != nil, model.blocked.background { BlockedSection(blocked: Blocked(background: true), hasSchedule: true) }
            Section {
                Picker("Clean up", selection: kind) {
                    Text("Only when you start it").tag(Schedule.Kind?.none)
                    Divider()
                    Text("Once a day").tag(Schedule.Kind?.some(.daily))
                    Text("Every week").tag(Schedule.Kind?.some(.weekly))
                    Text("Every month").tag(Schedule.Kind?.some(.monthly))
                }
                if let schedule = config.cleanupSchedule {
                    let shown = Binding(get: { config.cleanupSchedule ?? schedule }, set: { config.cleanupSchedule = $0 })
                    ScheduleTimes(schedule: shown)
                    Toggle("Don't start on battery power", isOn: shown.onlyOnPower)
                }
            } footer: {
                Text(explanation).foregroundStyle(.secondary)
            }
            Section("Replaced versions") {
                NumberField(title: "Always keep the newest", unit: "version", value: $config.keepVersions, range: 1...1000)
                NumberField(title: "Keep all of them for", unit: "day", value: $config.keepDays, range: 0...3650)
            }
            Section("Deleted files") {
                Toggle("Keep forever", isOn: Binding(get: { config.keepDeletedDays == 0 }, set: { config.keepDeletedDays = $0 ? 0 : 180 }))
                if config.keepDeletedDays > 0 {
                    NumberField(title: "Keep for", unit: "day", value: $config.keepDeletedDays, range: 1...3650, step: 10)
                }
            }
            Section {
                Button("Clean Up Now…") {
                    dismiss()  // questions and results are shown on the window behind this one
                    backup.cleanUp()
                }
                    .disabled(backup.isBusy || config != backup.config)
            } footer: {
                if config != backup.config { Text("Click OK to save these changes before cleaning up.").foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
    }
}

private struct ConnectionPage: View {
    @ObservedObject var backup: BackupModel
    @Binding var config: BackupConfig
    /// Stays when the login is forgotten, so that another one can be entered.
    @State private var share: NetworkShare?
    @State private var user = ""
    @State private var password = ""
    @State private var result: String?
    @State private var failed = false
    @State private var busy = false

    var body: some View {
        Form {
            if let share = backup.share ?? share {
                Section {
                    LabeledContent("Network drive", value: share.address)
                    TextField("User name", text: $user)
                    SecureField("Password", text: $password, prompt: Text(backup.hasLogin ? "Saved" : ""))
                    HStack {
                        Button("Save Login") { save(share) }.disabled(user.isEmpty || password.isEmpty || busy || backup.isBusy)
                        if backup.hasLogin {
                            Button("Forget Login") {
                                do { try backup.forgetLogin(); config.share = nil; show(nil, "The login was removed.") } catch { show(error, "") }
                            }
                            .disabled(busy || backup.isBusy)
                        }
                        if busy { ProgressView().controlSize(.small) }
                    }
                    if let result { Text(result).foregroundStyle(failed ? Color.red : .primary) }
                } footer: {
                    Text("With a login, TurnBackTime connects to the drive by itself when it isn't connected. The password is kept in the Keychain of this Mac, not in the backup.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section { Text("This backup isn't on a network drive that is connected now. If it should be, connect to it in Finder and open this page again.") }
            }
            Section {
                Toggle("Keep backing up without the drive", isOn: $config.offline)
                if config.offline {
                    Picker("Use at most", selection: $config.offlineLimit) {
                        ForEach(Array(Set([5, 10, 20, 50, 100, config.offlineLimit])).sorted(), id: \.self) { Text("\($0) GB").tag($0) }
                    }
                }
            } footer: {
                Text("What is new is kept on this Mac and copied when the drive is back. Until then it doesn't protect against losing this Mac. At least 10% of the disk always stays free, and files that don't fit wait for the drive.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { (share, user) = (backup.share, backup.share?.user ?? "") }
    }

    private func save(_ share: NetworkShare) {
        var share = share
        share.user = user.trimmingCharacters(in: .whitespaces)
        busy = true
        result = nil
        backup.saveLogin(share, password: password) { outcome in
            busy = false
            switch outcome {
            case .failure(let error): show(error, "")
            case .success(let tested):
                config.share = share
                password = ""
                if let other = share.otherUserConnected {
                    return show(nil, "The login was saved, but isn't used yet\(tested ? "" : ", and the password wasn't tested"). \(other).")
                }
                show(nil, tested ? "The login works, and was saved."
                    : "Saved, but not tested: this Mac is connected to \(share.host) already, and macOS doesn't check a password then. To test it, eject the drive in Finder, wait a minute, and save the login again.")
            }
        }
    }

    private func show(_ error: Error?, _ success: String) {
        failed = error != nil
        result = error.map { "\($0)" } ?? success
    }
}

private struct EncryptionPage: View {
    @ObservedObject var backup: BackupModel
    @State private var password = ""
    @State private var again = ""
    @State private var result: String?
    @State private var busy = false

    var body: some View {
        Form {
            if backup.isEncrypted {
                Section {
                    SecureField("New password", text: $password)
                    SecureField("Again", text: $again)
                    Button("Change Password") {
                        busy = true
                        backup.changePassword(to: password) { error in
                            busy = false
                            result = error.map { "\($0)" } ?? "The password was changed."
                            if error == nil { password = ""; again = "" }
                        }
                    }
                    .disabled(password.isEmpty || password != again || busy)
                    if let result { Text(result) }
                } header: {
                    Text("This backup is encrypted")
                } footer: { PasswordAdvice() }
            } else {
                Section {
                    Text("This backup isn't encrypted. Anyone who can open the network drive can read it.")
                } footer: {
                    Text("Encryption is chosen when a backup is created. To encrypt this one, add a new backup.").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct PasswordAdvice: View {
    var body: some View {
        Text("Keep the password somewhere that isn't this Mac, such as a password manager on your phone. Without it, nobody can read the backup on another Mac, and it can't be reset.")
            .foregroundStyle(.secondary)
    }
}
