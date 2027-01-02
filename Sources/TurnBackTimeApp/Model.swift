import Network
import SwiftUI
import TurnBackTimeCore

struct Message: Identifiable {
    let id = UUID()
    var title: String
    var text: String
    /// What can be done about it. Without any there is only OK.
    var choices: [Choice] = []

    struct Choice: Identifiable {
        var title: String
        var action: () -> Void
        var id: String { title }
    }
}

final class AppModel: ObservableObject {
    enum Sheet: Identifiable {
        case add
        /// Chooses a backup that exists. The path is where to start, if that is known.
        case existing(String?)
        case connect(String, NetworkLogin?)
        var id: String {
            switch self {
            case .add: "add"
            case .existing: "existing"
            case .connect(let path, _): path
            }
        }
    }

    let home: Home
    @Published var backups: [BackupModel] = []
    @Published var selection: String?
    @Published var sheet: Sheet?
    @Published var message: Message?

    init(home: Home = Home()) {
        self.home = home
        reload()
        updateAgent()
        // Scheduled backups run in another process.
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.backups.forEach { $0.checkElsewhere() } }
        watchForDrives()
    }

    deinit {
        timer?.invalidate()
        driveTimer?.invalidate()
        network.cancel()
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        active.map(NotificationCenter.default.removeObserver)
    }

    private var timer: Timer?
    private var driveTimer: Timer?
    private let network = NWPathMonitor()
    private var observers: [NSObjectProtocol] = []
    private var active: NSObjectProtocol?
    @Published private(set) var blocked = Blocked()

    /// Finishes backups that were made without the drive, soon after it is back.
    private func watchForDrives() {
        let look = { [weak self] (seconds: Double) in
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { self?.backups.forEach { $0.finishWhenBack() } }
        }
        // Right after connecting, a server often can't be found yet.
        network.pathUpdateHandler = { path in if path.status == .satisfied { [3, 15].forEach(look) } }
        network.start(queue: .main)
        observers = [NSWorkspace.didMountNotification, NSWorkspace.didWakeNotification].map {
            NSWorkspace.shared.notificationCenter.addObserver(forName: $0, object: nil, queue: .main) { _ in look(3) }
        }
        active = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.lookForBlocks() }
        // For a drive that was switched off, which macOS doesn't tell about.
        driveTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in look(0) }
    }

    /// Makes macOS run the schedule, or stop doing that, after a change in the settings.
    func updateAgent() {
        // One with a mistake in its settings isn't in the list. The schedule tells about that.
        let isIncomplete = home.names().contains { name in !backups.contains { $0.name == name } }
        do { try ScheduleAgent.update(home, needed: isIncomplete || backups.contains { $0.config.needsAgent(isShared: !$0.others.isEmpty) }) { [weak self] in self?.lookForBlocks() } } catch {
            // Without a schedule, it is only about reminders. The Backup tab says that they don't work.
            if backups.contains(where: { $0.config.hasSchedule }) {
                message = Message(title: "The schedule can't be turned on", text: "macOS says: \(error.localizedDescription)\n\nMoving TurnBackTime to the Applications folder may help.")
            }
        }
        lookForBlocks()
    }

    /// Again whenever the user comes back to the app, maybe from the settings.
    func lookForBlocks() { Blocked.look(home) { if self.blocked != $0 { self.blocked = $0 } } }

    func reload(select name: String? = nil) {
        backups = home.names().compactMap { name in
            if let existing = backups.first(where: { $0.name == name }) { return existing }
            do { return try BackupModel(name: name, home: home) } catch {
                message = Message(title: "\(name) can't be opened", text: "\(error)")
                return nil
            }
        }
        let current = backups.contains { $0.name == selection } ? selection : nil
        selection = name ?? current ?? backups.first?.name
    }

    var selected: BackupModel? { backups.first { $0.name == selection } }

    /// What to ask about, once that is known.
    private var deleting: BackupModel?

    /// Asks first.
    func delete(_ backup: BackupModel) {
        guard !backup.isBusy, deleting == nil else { return }
        deleting = backup
        // Others can have joined since this Mac last looked, or one can have taken its place. When the
        // drive doesn't answer soon, this asks with what is known. Files of others stay in any case.
        let ask = {
            guard self.deleting === backup else { return }
            self.deleting = nil
            self.confirmDeleting(backup)
        }
        backup.lookForNew(then: ask)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: ask)
    }

    /// The safe choice is the first button, so that Return never deletes anything.
    private func confirmDeleting(_ backup: BackupModel) {
        guard !backup.isBusy, backups.contains(where: { $0 === backup }) else { return }
        let waiting = backup.summary?.waiting ?? 0
        let others = backup.others.map { "“\($0.name)”" }.joined(separator: ", ")
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Delete the backup “\(backup.name)”?"
        let what = if let why = backup.noPlace { "\(why), so there is nothing of it to delete." }
            else if others.isEmpty { "“Delete Backup” deletes every version stored in \(backup.config.destination), also of files you no longer have. This can't be undone." }
            else { "“Delete This Mac's Files” deletes every version of this Mac's files from \(backup.config.destination), also of files you no longer have. The files of \(others) stay. This can't be undone." }
        alert.informativeText = """
            \(what)

            “Remove from List” only makes this Mac forget it. You can add it again with File > Use Existing Backup.

            The files on your Mac stay as they are.
            """ + (waiting == 0 ? "" : "\n\n\(Format.size(waiting)) of new versions is only on this Mac, waiting to be copied to the drive. Both choices delete that.")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove from List")
        if backup.noPlace == nil { alert.addButton(withTitle: others.isEmpty ? "Delete Backup" : "Delete This Mac's Files").hasDestructiveAction = true }
        switch alert.runModal() {
        case .alertSecondButtonReturn: remove(backup, deletingData: false)
        case .alertThirdButtonReturn: remove(backup, deletingData: true)
        default: break
        }
    }

    func remove(_ backup: BackupModel, deletingData: Bool) {
        backup.remove(deletingData: deletingData) { left in
            self.reload()
            self.updateAgent()
            guard !left.isEmpty else { return }
            self.message = Message(title: "The backup was deleted, but its folder is still there",
                                   text: "TurnBackTime didn't make these files, so they were left in \(backup.config.destination):\n" + left.prefix(10).joined(separator: "\n"))
        }
    }

}

/// One backup in the window. Browsing happens on the main thread, which is quick because it
/// only touches the catalog on this Mac; everything involving the share runs in the background.
final class BackupModel: ObservableObject, Identifiable {
    struct Shown: Identifiable {
        var path: String
        var id: String { path }
    }

    enum Work {
        case backup(BackupReport)
        case restore(RestoreReport)
        case cleanup
        case delete
    }

    let name: String
    let home: Home
    private(set) var repo: Repository
    /// For looking into the backup. The same as `repo`, or about another computer in it.
    private(set) var browsed: Repository
    /// The other computers in this backup.
    @Published private(set) var others: [Computer] = []
    /// Why this Mac has no files of its own in this backup, if that is so.
    @Published private(set) var noPlace: String?
    /// When each of them last made a complete backup, as far as this Mac knows.
    @Published private(set) var othersLastRun: [Int64: Date] = [:]
    /// Which of them were too long without one, at the time of this Mac's own last backup.
    @Published private(set) var lateOthers: Set<Int64> = []
    /// Whose files the Recovery tab shows. Nil for this Mac.
    @Published var viewing: Int64? { didSet { if viewing != oldValue { browse(); generation += 1 } } }
    @Published private(set) var browsedRuns: [RunInfo] = []
    @Published private(set) var config: BackupConfig
    @Published private(set) var work: Work?
    @Published private(set) var workStarted = Date()
    @Published private(set) var stopping = false
    @Published private(set) var activity: [Activity] = []
    /// The same with the cleanups, for the Log tab.
    @Published private(set) var log: [Activity] = []
    @Published private(set) var runs: [RunInfo] = []
    @Published private(set) var summary: Repository.Summary?
    /// Goes up when the recovery tree needs to be read again.
    @Published private(set) var generation = 0
    @Published var message: Message?
    @Published var askPassword: (() -> Void)?
    /// A file whose versions are shown.
    @Published var showing: Shown?
    /// What the Recovery tab should go to and select.
    @Published var reveal: [String] = []
    /// Whether it is finding out what the other computers did since, and why that didn't work the last time.
    @Published private(set) var isHearing = false
    @Published private(set) var whyOld: String?
    /// Whether the drive can't be reached now. Nil when that isn't known.
    @Published private(set) var isAway: Bool?
    /// Whether the settings are open.
    var isEditing = false
    private let stop = StopFlag()

    var id: String { name }
    var isBusy: Bool { work != nil }
    /// Whether the work is a backup or cleanup in another process, such as a scheduled one.
    var isElsewhere: Bool { elsewhere != nil }
    private var elsewhere: Running?
    var canStop: Bool { if case .backup = work { true } else { isElsewhere } }
    private var stamp: Int64 = 0
    private var restoreStamp: Int64 = 0
    var isEncrypted: Bool { repo.isEncrypted }
    var lastSuccess: Activity? { activity.first { $0.error == nil } }

    /// What is wrong when there was no complete backup for too long.
    func lateness(_ now: Date = Date()) -> String? {
        guard let days = config.daysLate(since: home.lastOnTheDrive(name, activity, now), now) else { return nil }
        let time = Format.count(days, "day")
        guard let last = lastSuccess else { return "Not backed up yet, for \(time)" }
        return last.offline == true ? "Nothing copied to the drive for \(time)" : "Not backed up for \(time)"
    }

    init(name: String, home: Home) throws {
        self.name = name
        self.home = home
        let config = try home.load(name)
        self.config = config
        repo = try Repository(config, home: home)
        browsed = repo
        refresh()
    }

    private func browse() {
        browsed = repo
        if let viewing, let other = try? Repository(config, home: home) {
            other.viewing = viewing
            browsed = other
        }
        browsedRuns = viewing == nil ? runs : (try? browsed.completeRuns()) ?? []
    }

    /// Follows what other processes do with this backup.
    func checkElsewhere() {
        if work != nil && elsewhere == nil { return }  // our own work
        if let running = home.running(name), running.process != getpid() {
            if elsewhere == nil { stopping = false }
            elsewhere = running
            workStarted = running.started
            work = running.cleaning == true ? .cleanup : .backup(BackupReport(running))
        } else if elsewhere != nil {
            elsewhere = nil
            work = nil
            stopping = false
            refresh()
            backUpAgain()
        } else if home.activityStamp(name) != stamp { refresh() } else if home.restoreStamp(name) != restoreStamp { readLog() }
    }

    /// Looks for the drive, which can take a while when it isn't there. What was known stays
    /// until then, unless the user asks to look `again`.
    func checkDrive(again: Bool = false, then: @escaping () -> Void = {}) {
        if again { isAway = nil }
        looking.append(then)
        guard looking.count == 1 else { return }
        let config = config, home = home
        DispatchQueue.global(qos: .userInitiated).async {
            let away = (try? Repository(config, home: home))?.isDriveAway() ?? false
            DispatchQueue.main.async {
                let then = self.looking
                self.looking = []
                if self.isAway != away { self.isAway = away }
                then.forEach { $0() }
            }
        }
    }

    /// Hears from the drive what the other computers did since this Mac last looked, and shows it when it is there.
    func lookForNew(then: @escaping () -> Void = {}) {
        hearing.append(then)
        guard hearing.count == 1 else { return }
        isHearing = true
        func done(_ problem: String?, isNew: Bool = false) {
            let then = hearing
            hearing = []
            isHearing = false
            whyOld = problem
            if isNew { refresh() }
            then.forEach { $0() }
        }
        checkDrive {
            if self.isAway == true { return done("The backup drive isn't connected") }
            let config = self.config, home = self.home
            self.line.async {
                let result = Result { try Repository(config, home: home).lookForNew() }
                DispatchQueue.main.async {
                    switch result {
                    case .success(let isNew): done(nil, isNew: isNew)
                    case .failure(let error): done("\(error)")
                    }
                }
            }
        }
    }

    /// Copies what waits on this Mac if the drive is back. A schedule does that by itself.
    func finishWhenBack() {
        func isNeeded() -> Bool { !isBusy && !isEditing && Scheduler.isLeftToTheApp(config, home: home) }
        guard isNeeded() else { return }
        checkDrive { if self.isAway == false, isNeeded() { self.backUp(quietly: true) } }
    }

    /// What to do when that is known.
    private var looking: [() -> Void] = []
    private var hearing: [() -> Void] = []
    /// Only one of them can use the backup at a time.
    private let line = DispatchQueue(label: "turnbacktime.work", qos: .userInitiated)

    /// How much is in every folder, see `Repository.folderSizes`. Worked out in the background, and
    /// kept until something changes, so that coming back to the Recovery tab doesn't take it again.
    func folderSizes(at moment: Moment, then: @escaping ([Int64: Int64]) -> Void) {
        if let sizes, sizes.generation == generation, sizes.moment == moment { return then(sizes.bytes) }
        let config = config, home = home, viewing = viewing, generation = generation
        DispatchQueue.global(qos: .userInitiated).async {
            guard let repo = try? Repository(config, home: home) else { return }
            repo.viewing = viewing
            guard let bytes = try? repo.folderSizes(at: moment) else { return }
            DispatchQueue.main.async {
                guard generation == self.generation else { return }  // somebody asks again for the new one
                self.sizes = (generation, moment, bytes)
                then(bytes)
            }
        }
    }

    /// What every computer has in the backup, see `Repository.usage`. In the background and kept, like the sizes.
    func findUsage(then: @escaping (Repository.Usage) -> Void) {
        if let usage, usage.generation == generation { return then(usage.of) }
        let config = config, home = home, generation = generation
        DispatchQueue.global(qos: .userInitiated).async {
            guard let found = try? Repository(config, home: home).usage() else { return }
            DispatchQueue.main.async {
                guard generation == self.generation else { return }
                self.usage = (generation, found)
                then(found)
            }
        }
    }

    private var usage: (generation: Int, of: Repository.Usage)?

    /// What a backup did with every file. Nil when that can't be read.
    func changes(in run: RunInfo) async -> ChangeList? {
        let config = config, home = home
        return await Task.detached(priority: .userInitiated) { try? Repository(config, home: home).changes(in: run) }.value
    }

    private var sizes: (generation: Int, moment: Moment, bytes: [Int64: Int64])?

    func refresh() {
        stamp = home.activityStamp(name)
        summary = try? repo.summary()  // first, see `putBackAfterCrash`
        activity = (try? repo.activity()) ?? []
        readLog()
        runs = (try? repo.completeRuns()) ?? []
        others = (try? repo.others()) ?? []
        noPlace = (try? repo.noPlace())??.description
        let lastRuns = (try? repo.othersLastRun()) ?? [], known = home.lastOnTheDrive(name, activity)
        othersLastRun = Dictionary(uniqueKeysWithValues: lastRuns.filter(\.isComplete).map { ($0.computer.id, $0.last) })
        lateOthers = Set(lastRuns.filter { $0.computer.daysLate(since: $0.last, known) != nil }.map(\.computer.id))
        if let viewing, !others.contains(where: { $0.id == viewing }) { self.viewing = nil }
        browse()
        generation += 1
        if whyOld != nil { lookForNew() }  // a backup can have solved that
    }

    private func readLog() {
        restoreStamp = home.restoreStamp(name)
        log = (try? repo.log()) ?? []
    }

    func save(_ new: BackupConfig) throws {
        try home.save(new)
        config = new
        repo = try Repository(new, home: home)
        refresh()
    }

    /// Runs work on its own copy of the repository, away from the main thread.
    /// `quietly` is for what the user didn't start: a failure is then only in the log.
    private func perform<T>(_ initial: Work, _ title: String, quietly: Bool = false, _ body: @escaping (Repository) throws -> T, then: @escaping (T) -> Void) {
        guard !isBusy else { return }
        work = initial
        workStarted = Date()
        stopping = false
        stop.value = false
        let config = config, home = home, viewing = viewing
        line.async {
            let result = Result {
                let repo = try Repository(config, home: home)
                repo.viewing = viewing
                return try body(repo)
            }
            DispatchQueue.main.async {
                self.work = nil
                // Taking something out of the backup doesn't change what is in it.
                if case .restore = initial { self.readLog() } else { self.refresh() }
                switch result {
                case .success(let value): then(value)
                case .failure(is Cancelled): break
                case .failure where quietly: break
                case .failure(is PasswordNeeded): self.askPassword = { self.perform(initial, title, body, then: then) }
                case .failure(let error): self.message = Message(title: title, text: "\(error)")
                }
                self.backUpAgain()
            }
        }
    }

    /// Whether to start another backup after the current work.
    private var isAnotherWaiting = false

    private func backUpAgain() {
        guard isAnotherWaiting else { return }
        isAnotherWaiting = false
        backUp()
    }

    /// Adds folders to this backup, and backs up now, or after what is running.
    func include(_ folders: [String]) throws {
        guard let new = config.including(folders) else { throw BackupError("That didn't include everything. Use Choose Folders instead") }
        try save(new)
        if isBusy { isAnotherWaiting = true } else { backUp() }
    }

    /// Files that can't be read anyway, after a yes, so that the warnings about them stop.
    func leaveOut(_ failed: [String]) {
        // The log can be from before the user allowed it.
        let paths = failed.filter { !Failure.canRead($0) }
        if paths.isEmpty { return message = Message(title: "TurnBackTime can read \(failed.count == 1 ? "this" : "these") now", text: "The next backup includes \(failed.count == 1 ? "it" : "them").") }
        let alert = NSAlert()
        alert.messageText = paths.count == 1 ? "Leave out “\((paths[0] as NSString).lastPathComponent)” from now on?" : "Leave out these \(paths.count.formatted()) items from now on?"
        alert.informativeText = paths.prefix(8).map(OverviewTab.short).joined(separator: "\n") + (paths.count > 8 ? "\nand \((paths.count - 8).formatted()) more" : "")
            + "\n\nmacOS doesn't let TurnBackTime read \(paths.count == 1 ? "it" : "them"). \(FullDiskAccess.isOn ? "" : "To back \(paths.count == 1 ? "it" : "them") up, turn on Full Disk Access instead. ")What was backed up earlier is kept like deleted files. To include \(paths.count == 1 ? "it" : "them") again, open Choose Folders and go to Exclusions."
        alert.addButton(withTitle: "Leave Out")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        untick(paths)
    }

    /// Leaves out files and folders as Choose Folders does. A pattern would also count for the other sources.
    func untick(_ paths: [String]) {
        do { try save(config.leavingOut(paths)) } catch { message = Message(title: "The settings couldn't be saved", text: "\(error)") }
    }

    /// Whether this file or folder is currently included in this Mac's backup and can be excluded.
    func canExclude(_ path: String, isFolder: Bool) -> Bool {
        viewing == nil && config.canLeaveOut(path, isFolder: isFolder)
    }

    private func show(_ work: Work) { DispatchQueue.main.async { if self.isBusy { self.work = work } } }

    func backUp(quietly: Bool = false) {
        let limit = Throttle(), stop = stop
        perform(.backup(BackupReport()), "The backup didn't finish", quietly: quietly, { repo in
            try Backup.run(repo, cancelled: { stop.value }, progress: { r in if limit.ready() { self.show(.backup(r)) } })
        }, then: { _ in })
    }

    func stopBackup() {
        stopping = true
        isAnotherWaiting = false
        if let elsewhere { elsewhere.stop() } else { stop.value = true }
    }

    typealias Request = Restore.Item

    /// Asks where to restore to when `elsewhere` is set, and what to do with files that are in the way.
    func restore(_ requests: [Request], elsewhere: Bool) {
        guard !requests.isEmpty else { return }
        // The same path on this Mac can be a different file.
        let elsewhere = elsewhere || viewing != nil
        var folder: String?
        if elsewhere {
            guard let chosen = Self.chooseFolder(message: "Choose a folder to restore into", prompt: "Restore Here") else { return }
            folder = chosen
        }
        let targets = requests.map { r in folder.map { $0 + "/" + (r.path as NSString).lastPathComponent } ?? r.path }
        let existing = targets.filter { FileManager.default.fileExists(atPath: $0) }
        var overwrite = false
        if !existing.isEmpty {
            let alert = NSAlert()
            alert.messageText = existing.count == 1 ? "“\((existing[0] as NSString).lastPathComponent)” already exists." : "\(existing.count) of these items already exist."
            alert.informativeText = "Replacing puts back the files from the backup. Changes made since then are lost. Files that aren't in the backup stay."
            // The safe choice comes first, so that Return never replaces anything.
            alert.addButton(withTitle: "Only Restore What's Missing")
            alert.addButton(withTitle: "Replace").hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: overwrite = false
            case .alertSecondButtonReturn: overwrite = true
            default: return
            }
        }
        run(requests, to: folder, overwrite: overwrite) { report in
            var lines = ["\(Format.count(report.restored, "file")) restored (\(Format.size(report.bytes)))."]
            if !report.skipped.isEmpty { lines.append("\(Format.count(report.skipped.count, "file")) left alone because they already exist.") }
            if !report.notes.isEmpty { lines.append("Not every detail could be restored:\n" + report.notes.prefix(5).joined(separator: "\n")) }
            if !report.failures.isEmpty { lines.append("Failed:\n" + report.failures.prefix(10).joined(separator: "\n")) }
            self.message = Message(title: report.failures.isEmpty ? "Restore finished" : "Some files couldn't be restored", text: lines.joined(separator: "\n\n"))
        }
    }

    private func run(_ requests: [Request], to folder: String?, overwrite: Bool, isLogged: Bool = true, then: @escaping (RestoreReport) -> Void) {
        let limit = Throttle()
        perform(.restore(RestoreReport()), "The restore didn't finish", { repo in
            try Restore.run(repo, requests, to: folder, overwrite: overwrite, isLogged: isLogged) { if limit.ready() { self.show(.restore($0)) } }
        }, then: then)
    }

    private static let copies = NSTemporaryDirectory() + "TurnBackTime"

    /// Copies that were opened aren't encrypted, so they don't stay. Not right away: they can still be open.
    static func removeOldCopies(in folder: String = copies, before: Date = Date() - 86400) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where UUID(uuidString: name) != nil {
            let path = folder + "/" + name
            guard let made = try? FileManager.default.attributesOfItem(atPath: path)[.creationDate] as? Date, made < before else { continue }
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// As for a download: macOS asks before it runs a program from another computer.
    static func quarantine(_ path: String) {
        let value = Data(String(format: "0083;%08x;TurnBackTime;", Int(Date().timeIntervalSince1970)).utf8)
        _ = value.withUnsafeBytes { setxattr(path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
    }

    /// Opens an old version without touching the original.
    func openCopy(of path: String, version: Int64) {
        let isOfAnother = viewing != nil
        withCopy(of: path, version: version, in: "Copy", "The copy can't be opened") { copy in
            if isOfAnother { Self.quarantine(copy) }
            NSWorkspace.shared.open(URL(fileURLWithPath: copy))
        }
    }

    /// Whether there is a file on this Mac now to compare a version with.
    func canCompare(_ path: String) -> Bool {
        var s = stat()
        return stat(path, &s) == 0 && s.st_mode & S_IFMT == S_IFREG
    }

    /// Shows what is different between a version and the file on this Mac.
    func compare(_ path: String, version: VersionInfo, with tool: CompareTool? = .current()) {
        guard let tool else {
            message = Message(title: "No program to compare files with", text: "Choose one in the settings of TurnBackTime (⌘,), such as Kaleidoscope, Beyond Compare or FileMerge.")
            return
        }
        let isOfAnother = viewing != nil
        // The folder tells the two apart, because they have the same name.
        withCopy(of: path, version: version.id, in: "Backup of " + Self.stamp(version.backedUp), "The files can't be compared") { copy in
            if isOfAnother { Self.quarantine(copy) }
            tool.compare(copy, with: path) { why in self.message = Message(title: "\(tool.name) couldn't be opened", text: why) }
        }
    }

    static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm"
        return f.string(from: date)
    }

    private func withCopy(of path: String, version: Int64, in name: String, _ title: String, then: @escaping (String) -> Void) {
        let folder = Self.copies + "/" + UUID().uuidString + "/" + name
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        run([Request(path: path, selection: .version(version))], to: folder, overwrite: false, isLogged: false) { report in
            let copy = folder + "/" + (path as NSString).lastPathComponent
            guard report.restored == 1 else { return self.message = Message(title: title, text: report.failures.joined(separator: "\n")) }
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: copy) {
                self.message = Message(title: "This is a symbolic link", text: "It pointed to \(target). There is nothing in it to open.")
            } else { then(copy) }
        }
    }

    /// Shows what would be deleted, and does it after a yes.
    func cleanUp() {
        let title = "The cleanup didn't finish"
        perform(.cleanup, title, { try $0.cleanup(dryRun: true) }) { plan in
            guard plan.expiredVersions > 0 || plan.rewrittenFiles > 0 else {
                self.message = Message(title: "There is nothing to clean up", text: "Every version in the backup still has to be kept.")
                return
            }
            let alert = NSAlert()
            alert.messageText = "Delete \(Format.count(Int(plan.expiredVersions), "old version")) and free about \(Format.size(max(0, plan.bytesBefore - plan.bytesAfter)))?"
            alert.informativeText = "Deleted versions can't be restored any more."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Clean Up").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            self.perform(.cleanup, title, { try $0.cleanup() }) { r in
                self.message = Message(title: r.problems.isEmpty ? "Cleanup finished" : "Cleanup finished with problems",
                                       text: (["\(Format.size(max(0, r.bytesBefore - r.bytesAfter))) freed."] + r.problems + r.warnings).joined(separator: "\n"))
            }
        }
    }

    /// Deletes a file or folder that is no longer on this Mac from the backup too, after a yes.
    func purge(_ path: String, isFolder: Bool) {
        let title = "It couldn't be deleted from the backup", name = (path as NSString).lastPathComponent
        perform(.cleanup, title, { try $0.cleanup(dryRun: true, purging: path) }) { plan in
            let alert = NSAlert()
            alert.messageText = "Delete “\(name)” from the backup?"
            alert.informativeText = Self.explain(purge: plan, isFolder: isFolder)
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Delete").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            self.perform(.cleanup, title, { try $0.cleanup(purging: path) }) { r in
                let freed = max(0, r.bytesBefore - r.bytesAfter)
                self.message = Message(title: r.problems.isEmpty ? "“\(name)” is deleted from the backup" : "“\(name)” is deleted from the backup, but with problems",
                                       text: ((freed > 0 ? ["\(Format.size(freed)) freed."] : []) + r.problems + r.warnings).joined(separator: "\n"))
            }
        }
    }

    static func explain(purge plan: CleanupReport, isFolder: Bool) -> String {
        let versions = Format.count(Int(plan.expiredVersions), "version")
        let what = !isFolder ? plan.expiredVersions == 1 ? "Its only version can't" : "None of its \(versions) can"
            : plan.purgedFiles == 0 ? "This empty folder can't"
            : "\(plan.purgedFiles == 1 ? "The only file" : "All \(Format.count(Int(plan.purgedFiles), "file"))") in it, with \(versions), can't"
        let freed = max(0, plan.bytesBefore - plan.bytesAfter)
        let space = freed > 0 ? "This frees about \(Format.size(freed))."
            : plan.purgedBytes > 0 ? "It uses \(Format.size(plan.purgedBytes)). That space is freed by a later cleanup, when enough around it is unused too."
            : "This doesn't free any space, because other files in the backup have the same contents."
        return "\(what) be restored any more. This can't be undone.\n\n\(space)"
    }

    func remove(deletingData: Bool, then: @escaping ([String]) -> Void) {
        perform(.delete, deletingData ? "The backup couldn't be deleted" : "The backup couldn't be removed", { repo in
            if deletingData, try !repo.others().isEmpty { return try repo.leave() }
            if deletingData { return try repo.deleteEverything() }
            try repo.forget()
            return []
        }, then: then)
    }

    var hasLogin: Bool { config.share.map(home.hasNetworkPassword) ?? false }

    /// The network drive this backup is on, as far as is known. Nil for a local disk.
    var share: NetworkShare? { config.share ?? NetworkShare.containing(config.destination) }

    /// Tries the login, and keeps it unless it is wrong. Tells whether it could be tried.
    func saveLogin(_ share: NetworkShare, password: String, then: @escaping (Result<Bool, Error>) -> Void) {
        let home = home
        var tested = false
        background({ _ in
            tested = try share.check(password: password)
            try home.saveNetworkPassword(password, for: share)
        }, then: { error in
            if let error { return then(.failure(error)) }
            var new = self.config
            new.share = share
            then(Result { try self.save(new); return tested })
        })
    }

    func forgetLogin() throws {
        guard let share = config.share else { return }
        home.dropNetworkPassword(for: share, usedBy: name)
        var new = config
        new.share = nil
        try save(new)
    }

    func enterPassword(_ password: String, then: @escaping (Error?) -> Void) {
        background({ try $0.enterPassword(password) }, then: then)
    }

    func changePassword(to password: String, then: @escaping (Error?) -> Void) {
        background({ try $0.changePassword(to: password) }, then: then)
    }

    private func background(_ body: @escaping (Repository) throws -> Void, then: @escaping (Error?) -> Void) {
        let config = config, home = home
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: Error?
            do { try body(Repository(config, home: home)) } catch { failure = error }
            DispatchQueue.main.async { then(failure) }
        }
    }

    static func chooseFolder(message: String, prompt: String, startingAt start: String? = nil) -> String? {
        let panel = NSOpenPanel()
        if let start { panel.directoryURL = URL(fileURLWithPath: start) }
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = message
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}

final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}

/// Keeps progress updates from flooding the window.
final class Throttle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    func ready() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard Date().timeIntervalSince(last) > 0.15 else { return false }
        last = Date()
        return true
    }
}
