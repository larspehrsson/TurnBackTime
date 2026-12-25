import ArgumentParser
import Foundation
import TurnBackTimeCore

@main
struct TurnBack: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "turnback",
        abstract: "Backs up folders to a network drive and keeps earlier versions of every file.",
        subcommands: [Init.self, Run.self, List.self, Versions.self, RestoreCommand.self, Status.self,
                      Verify.self, Cleanup.self, Purge.self, Connect.self, Password.self, Login.self, Rebuild.self, Unlock.self,
                      Delete.self])
}

struct BackupName: ParsableArguments {
    @Option(name: [.customShort("b"), .customLong("backup")], help: "Which backup to use. Not needed when there is only one.")
    var name: String?

    func open() throws -> Repository {
        if let name { return try Repository(named: name) }
        let names = Home().names()
        guard let only = names.first else { throw BackupError("There are no backups yet. Create one with: turnback init") }
        guard names.count == 1 else { throw BackupError("Choose a backup with --backup: \(names.joined(separator: ", "))") }
        return try Repository(named: only)
    }
}

/// For looking at the files of another computer in the same backup.
struct Whose: ParsableArguments {
    @Option(help: "The name of another computer in this backup, to use its files.") var computer: String?

    func apply(_ repo: Repository) throws -> Repository {
        guard let computer else {
            guard let why = try repo.noPlace() else { return repo }
            let others = try repo.others().map(\.name).joined(separator: ", ")
            throw BackupError("\(why). For the files of another computer, use --computer\(others.isEmpty ? " <name>" : ": \(others)")")
        }
        // It can have made backups since this Mac last looked, or be new.
        var problem: Error?
        do { _ = try unlocking(repo) { try repo.lookForNew(log: note) } } catch { problem = error }
        let all = try repo.computers()
        guard let c = all.first(where: { $0.name == computer }) else {
            if let problem { note("\(problem), so there can be newer computers.") }
            throw BackupError("There is no computer \"\(computer)\". There are: \(all.map(\.name).joined(separator: ", "))")
        }
        repo.viewing = c.id
        if let problem {
            let last = try repo.completeRuns().first.map { "is from \(when($0.finished))" } ?? "isn't finished yet"
            note("\(problem). The newest backup of \(c.name) that this Mac knows of \(last).")
        }
        return repo
    }
}

/// Asks for the password of the backup if its key can't be read from the Keychain, and tries again.
func unlocking<T>(_ repo: Repository, _ body: () throws -> T) throws -> T {
    do { return try body() } catch is PasswordNeeded {
        note("This backup is encrypted, and its key can't be read from the Keychain.")
        try repo.enterPassword(Password.ask("Password of this backup: "))
        return try body()
    }
}

// MARK: Output

func fullPath(_ path: String) -> String {
    var full = (path as NSString).expandingTildeInPath
    if !full.hasPrefix("/") { full = FileManager.default.currentDirectoryPath + "/" + full }
    // Not Foundation's "standardized" path: that turns /private/tmp into /tmp, which isn't
    // how the backup knows it.
    var parts: [Substring] = []
    for part in full.split(separator: "/") where part != "." {
        if part == ".." { _ = parts.popLast() } else { parts.append(part) }
    }
    return "/" + parts.joined(separator: "/")
}

func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

/// For a line that keeps updating: 2.70 GB and not 2.7 GB, so that the rest of it doesn't move back and forth.
func steadySize(_ bytes: Int64) -> String {
    let f = ByteCountFormatter()
    f.countStyle = .file
    f.zeroPadsFractionDigits = true
    return f.string(fromByteCount: bytes)
}

func when(_ date: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f.string(from: date)
}

func count(_ n: Int, _ one: String, _ many: String? = nil) -> String { "\(n.formatted()) \(n == 1 ? one : many ?? one + "s")" }

func pad(_ text: String, _ width: Int) -> String { String(repeating: " ", count: max(0, width - text.count)) + text }

func note(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

/// A single line that keeps updating, only when someone is watching.
final class ProgressLine {
    private let enabled = isatty(STDERR_FILENO) == 1
    private var last = Date.distantPast

    func show(_ text: @autoclosure () -> String) {
        guard enabled, Date().timeIntervalSince(last) > 0.2 else { return }
        last = Date()
        FileHandle.standardError.write(Data("\r\u{1B}[K\(text())".utf8))
    }

    func clear() { if enabled { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) } }
}

func show(_ title: String, _ lines: [String], limit: Int) {
    guard !lines.isEmpty else { return }
    print("\n\(title)")
    for line in lines.prefix(limit) { print("  \(line)") }
    if lines.count > limit { print("  ... and \((lines.count - limit).formatted()) more") }
}

// MARK: Commands

struct Init: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Create a new backup.")

    @Argument(help: "A name for the backup, such as MacBook.") var name: String
    @Option(name: .customLong("to"), help: "Folder to store it in, such as a connected network drive.") var destination: String
    @Option(name: [.short, .customLong("source")], help: "Folder to back up. Can be repeated.") var sources: [String]
    @Option(name: [.short, .customLong("exclude")], help: "What to leave out, as in .gitignore. Can be repeated.") var excludes: [String] = []
    @Flag(help: "Also back up node_modules, build output and other folders that can be recreated.") var includeRegenerable = false
    @Flag(help: "Leave out folders that git ignores, such as build output. Single files stay in the backup, and so do folders that are git repositories themselves.") var useGitignore = false
    @Flag(help: "Also back up what symbolic links point to, in its own place.") var followLinks = false
    @Flag(help: "Store everything unencrypted, readable by anyone who can open the destination.") var noEncryption = false
    @Flag(help: "Don't back up to this Mac when the destination isn't there.") var noOffline = false
    @Option(help: "The most to keep on this Mac until the destination is back, in GB.") var offlineLimit = 10
    @Option(help: "How many versions of each file to keep, however old.") var keepVersions = 10
    @Option(help: "Keep every replaced version for this many days.") var keepDays = 30
    @Option(help: "Keep deleted files for this many days. 0 is forever.") var keepDeletedDays = 180

    func run() throws {
        let sources = try Self.real(sources)
        let config = BackupConfig(name: name, destination: fullPath(destination) + "/\(name).turnbacktime", sources: sources,
                                  exclude: BackupConfig.defaultExcludes + excludes, skipRegenerable: !includeRegenerable,
                                  useGitignore: useGitignore, followLinks: followLinks, offline: !noOffline, offlineLimit: offlineLimit,
                                  keepVersions: keepVersions, keepDays: keepDays, keepDeletedDays: keepDeletedDays)
        _ = try Repository.create(config, password: noEncryption ? nil : Password.choose())
        print("Created \(config.destination)")
        print("Settings: \(Home().configPath(name))")
        print("See what would be backed up with: turnback backup --dry-run")
    }
}

extension Init {
    static func real(_ sources: [String]) throws -> [String] {
        try sources.map { path in
            let full = fullPath(path)
            guard let real = realpath(full, nil) else { throw BackupError("\(full) doesn't exist") }
            defer { free(real) }
            return String(cString: real)
        }
    }
}

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "backup", abstract: "Back up everything that changed.")

    @OptionGroup var backup: BackupName
    @Flag(help: "Only show what would happen.") var dryRun = false
    @Flag(help: "List everything that is left out because it can be recreated or a .gitignore says so, every file that waits for the drive, and every warning.") var verbose = false

    func run() throws {
        let repo = try backup.open()
        let line = ProgressLine()
        let began = Date()
        func start() throws -> BackupReport {
            try Backup.run(repo, dryRun: dryRun, log: note, progress: { p in
                line.show("\(count(p.filesSeen, "file")) checked, \(steadySize(p.bytesRead)) read, \(steadySize(p.bytesStored)) stored")
            })
        }
        let r = try unlocking(repo) {
            // The app can be finding out what other computers did, which is over soon. A backup or cleanup isn't.
            for _ in 0..<20 where !dryRun {
                do { return try start() } catch is Repository.BusyHere where Home().running(repo.config.name) == nil { sleep(1) }
            }
            return try start()
        }
        line.clear()
        print("\(dryRun ? "Would back up" : "Backed up") \(r.newFiles.formatted()) new and \(count(r.changedFiles, "changed file")). \(r.unchangedFiles.formatted()) unchanged, \(r.removedFiles.formatted()) deleted\(r.renamedFiles > 0 ? ", \(r.renamedFiles.formatted()) renamed" : "").")
        if dryRun { print("Up to \(size(r.bytesRead)) to read.") } else {
            print("Read \(size(r.bytesRead)), stored \(size(r.bytesStored)), in \(String(format: "%.1f", Date().timeIntervalSince(began))) seconds.")
        }
        if r.offline { print("The drive isn't there. What is new is kept on this Mac, and copied by the first backup with the drive.") }
        if r.waitingFiles > 0 { print("\(count(r.waitingFiles, "file")) (\(size(r.waitingFileBytes))) didn't fit on this Mac and will be backed up when the drive is back.") }
        if r.cloudOnly > 0 { print("\(count(r.cloudOnly, "item")) skipped: only in iCloud, not on this Mac.") }
        let limit = verbose ? Int.max : 10
        show("Left out, because they can be recreated (\(r.skippedFolders.count)):", dryRun || verbose ? r.skippedFolders : [], limit: limit)
        show("Left out, because of a .gitignore (\(r.ignored.count)):", dryRun || verbose ? r.ignored : [], limit: limit)
        show("Didn't fit on this Mac (\(r.waitingFiles)):", verbose ? r.waitingPaths : [], limit: limit)
        show("Warnings (\(r.warnings.count)):", r.warnings, limit: limit)
    }
}

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show what a folder contains in the backup, including deleted files.")

    @OptionGroup var backup: BackupName
    @OptionGroup var whose: Whose
    @Argument(help: "The original location of the folder.") var path: String = "/"

    func run() throws {
        for i in try whose.apply(backup.open()).list(fullPath(path)) {
            let name = i.name + (i.isFolder ? "/" : "") + (i.isDeleted ? "  (deleted)" : "")
            if i.isFolder { print("\(pad("", 10))  \(pad("", 19))  \(pad("", 12))  \(name)") } else {
                print("\(pad(size(i.size), 10))  \(when(i.modified))  \(pad(count(i.versions, "version") + (i.versions == 1 ? " " : ""), 12))  \(name)")
            }
        }
    }
}

struct Versions: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show all versions of a file.")

    @OptionGroup var backup: BackupName
    @OptionGroup var whose: Whose
    @Argument(help: "The original location of the file.") var path: String

    func run() throws {
        let all = try whose.apply(backup.open()).versions(of: fullPath(path))
        guard !all.isEmpty else { throw BackupError("\(fullPath(path)) is a folder. Use: turnback list") }
        print("\(pad("Version", 9))  \(pad("Size", 10))  Modified             Backed up")
        for v in all {
            let state = (v.isCurrent ? "  current" : v.id == all.first?.id ? "  deleted" : "") + (v.isOnThisMac ? "  (on this Mac)" : "")
            print("\(pad(String(v.id), 9))  \(pad(size(v.size), 10))  \(when(v.modified))  \(when(v.backedUp))\(state)")
        }
    }
}

struct RestoreCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restore", abstract: "Restore a file or folder, to where it was or somewhere else.",
        discussion: "Existing files are left alone unless you use --overwrite.")

    @OptionGroup var backup: BackupName
    @OptionGroup var whose: Whose
    @Argument(help: "The original location of the file or folder.") var path: String
    @Option(help: "A version number from \"turnback versions\". The newest if left out.") var version: Int64?
    @Option(help: "Restore as it was at this time: \"2026-12-23\" (end of that day) or \"2026-12-23 14:30\".") var at: String?
    @Option(name: .customLong("to"), help: "Folder to restore into, instead of the original location.") var folder: String?
    @Flag(help: "Replace files that already exist.") var overwrite = false

    func validate() throws {
        if version != nil && at != nil { throw ValidationError("Use either --version or --at, not both.") }
        if whose.computer != nil && folder == nil { throw ValidationError("Files of another computer can only be restored with --to.") }
        if let at, Restore.time(at) == nil { throw ValidationError("\"\(at)\" isn't a time. Use \"2026-12-23\" or \"2026-12-23 14:30\".") }
    }

    func run() throws {
        let line = ProgressLine()
        let selection: Restore.Selection = version.map { .version($0) } ?? at.flatMap(Restore.time).map { .at($0) } ?? .latest
        let repo = try whose.apply(backup.open())
        let r = try unlocking(repo) {
            try Restore.run(repo, [.init(path: fullPath(path), selection: selection)], to: folder.map(fullPath), overwrite: overwrite) {
                line.show("\(count($0.restored, "file")) restored, \(steadySize($0.bytes))")
            }
        }
        line.clear()
        print("Restored \(count(r.restored, "file")), \(size(r.bytes))\(r.backup.map { ", from the backup of \(when($0))" } ?? "").")
        show("Left alone, because they already exist (\(r.skipped.count)). Use --overwrite to replace them:", r.skipped, limit: 10)
        show("Restored, but not completely (\(r.notes.count)):", r.notes, limit: 10)
        show("Failed (\(r.failures.count)):", r.failures, limit: 50)
        if !r.failures.isEmpty { throw ExitCode.failure }
    }
}

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show backups and when they last ran.")

    func run() throws {
        let home = Home()
        if home.names().isEmpty { print("There are no backups yet. Create one with: turnback init") }
        for name in home.names() {
            let repo = try Repository(named: name)
            let s = try repo.summary()
            print(name)
            print("  Stored in    \(repo.config.destination)\(repo.isEncrypted ? " (encrypted)" : "")")
            let others = try repo.others()
            if !others.isEmpty { print("  Shared with  \(others.map(\.name).joined(separator: ", "))") }
            for (i, source) in repo.config.sources.enumerated() { print("  \(i == 0 ? "Backs up    " : "            ") \(source)") }
            print("  Contents     \(count(Int(s.files), "file")), \(size(s.bytes)); \(count(Int(s.versions), "version")) in \(size(s.stored))")
            if s.waiting > 0 { print("  Waiting      \(size(s.waiting)) only on this Mac\(s.waitingSince.map { ", since \(when($0))" } ?? "")") }
            if let last = try repo.activity().first(where: { $0.error == nil }), let n = last.waitingFiles {
                let example = last.waitingPaths?.first
                print("  Didn't fit   \(n == 1 ? example ?? "1 file" : count(n, "file") + (example.map { ", such as \($0)" } ?? "")). Waiting for the drive")
            }
            print("  Last backup  \(s.lastCompleteRun.map { when($0.finished) } ?? "never")")
            if let last = s.lastRun, !last.complete { print("  Interrupted  \(when(last.finished)). Run it again to continue") }
            print("  Settings     \(home.configPath(name))")
        }
    }
}

struct Verify: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Read the backup and check that nothing is damaged.",
        discussion: "With --repair, what is damaged is stored again from files that are still the same on this Mac.")

    @OptionGroup var backup: BackupName
    @Option(help: "Check only a random part, in percent.") var sample = 100.0
    @Flag(help: "Repair what is damaged, as far as this Mac still has it.") var repair = false

    func run() throws {
        let line = ProgressLine()
        let repo = try backup.open()
        let r = try unlocking(repo) {
            try repo.verify(percent: sample, repairing: repair, log: { line.clear(); note($0) }) {
                line.show("\(steadySize($0.bytes)) checked, \(count($0.problems.count, "problem"))")
            }
        }
        line.clear()
        print("Checked \(count(r.checked, "stored item")), \(size(r.bytes)).")
        if r.repaired > 0 { print("Repaired \(count(r.repaired, "problem")) with what is on this Mac.") }
        guard !r.problems.isEmpty else { print("Everything is fine\(r.repaired > 0 ? " now" : "")."); return }
        show("Problems (\(r.problems.count)):", r.problems, limit: 20)
        show("Files with a damaged version (\(r.affected.count)):", r.affected, limit: 50)
        if let why = r.repairError {
            print("Repairing stopped: \(why)")
        } else if repair {
            print("This Mac doesn't have the rest any more. If another computer has it, run this there too.")
        } else {
            print("To repair what is still the same on this Mac, run: turnback verify --repair --backup \"\(repo.config.name)\"")
        }
        throw ExitCode.failure
    }
}

struct Cleanup: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Delete versions that no longer need to be kept, and free their space.")

    @OptionGroup var backup: BackupName
    @Flag(help: "Only show what would happen.") var dryRun = false

    func run() throws {
        let repo = try backup.open()
        let r = try unlocking(repo) { try repo.cleanup(dryRun: dryRun, log: note) }
        print("\(dryRun ? "Would delete" : "Deleted") \(count(Int(r.expiredVersions), "old version")) and \(dryRun ? "rewrite" : "rewrote") \(count(r.rewrittenFiles, "data file")).")
        print("Size \(size(r.bytesBefore)) -> \(dryRun ? "about " : "")\(size(r.bytesAfter)).")
        show("Problems:", r.problems, limit: 20)
        show("Warnings:", r.warnings, limit: 20)
        if !r.problems.isEmpty { throw ExitCode.failure }
    }
}

struct Purge: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Delete a file or folder from the backup, with every version of it.",
        discussion: "Only for what is no longer on this Mac. Anything else would be backed up again.")

    @OptionGroup var backup: BackupName
    @Argument(help: "Where the file or folder was.") var path: String
    @Flag(help: "Only show what would happen.") var dryRun = false
    @Flag(help: "Don't ask.") var yes = false

    func run() throws {
        let repo = try backup.open(), path = fullPath(path), name = (path as NSString).lastPathComponent
        let plan = try repo.cleanup(dryRun: true, purging: path)
        print("\(path): \(count(Int(plan.purgedFiles), "file")) with \(count(Int(plan.expiredVersions), "version")), using \(size(plan.purgedBytes)) that nothing else uses.")
        if dryRun { return }
        if !yes {
            print("They can't be restored after this. Type \(name) to go on: ", terminator: "")
            guard readLine() == name else { throw BackupError("Nothing was deleted") }
        }
        let r = try unlocking(repo) { try repo.cleanup(purging: path, log: note) }
        print("Deleted. Size \(size(r.bytesBefore)) -> \(size(r.bytesAfter)).")
        if r.bytesBefore <= r.bytesAfter && plan.purgedBytes > 0 { print("The space is freed by a later cleanup, when enough around it is unused too.") }
        show("Problems:", r.problems, limit: 20)
        show("Warnings:", r.warnings, limit: 20)
        if !r.problems.isEmpty { throw ExitCode.failure }
    }
}

struct Connect: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Use an existing backup on this Mac, as one more computer or in place of another.",
        discussion: "Computers in one backup store the files they have in common only once. Everyone with the password can restore the files of all of them.")

    @Argument(help: "The .turnbacktime folder.") var path: String
    @Flag(help: "Add this Mac to the computers in the backup. Needs --source.") var add = false
    @Option(name: [.short, .customLong("source")], help: "With --add: folder to back up. Can be repeated.") var sources: [String] = []
    @Option(help: "Go on as this computer, which can't back up any more after that.") var replace: String?
    @Flag(help: "When the backup is damaged: go on without what can't be read.") var salvage = false

    func validate() throws {
        if add == sources.isEmpty { throw ValidationError("Use --add together with --source.") }
        if add && replace != nil { throw ValidationError("Use either --add or --replace, not both.") }
    }

    func run() throws {
        var password: String?
        func unlock(_ role: Role) throws -> Repository {
            do { return try Repository.connect(to: fullPath(path), password: password, as: role, salvaging: salvage, log: note) } catch is PasswordNeeded {
                password = try Password.ask("Password of this backup: ")
                return try Repository.connect(to: fullPath(path), password: password, as: role, salvaging: salvage, log: note)
            }
        }
        func connect(_ role: Role) throws -> Repository {
            do { return try unlock(role) } catch let e as ListsUnreadable {
                throw BackupError("A part of this backup is damaged (\(e.reason)). If another computer uses it, run this there first, because it may be able to repair it: turnback verify --repair. To go on without what can't be read, which its next backup makes so for every computer: --salvage")
            }
        }
        let repo: Repository
        do { repo = try connect(add ? .new(sources: Init.real(sources)) : .ask) } catch let choice as ChooseComputer {
            let names = choice.computers.map(\.name)
            guard let replace else {
                throw BackupError("\(choice).\nTo add this Mac: --add --source <folder>\nTo go on in place of one of them: --replace \"\(names[0])\"")
            }
            guard let c = choice.computers.first(where: { $0.name == replace }) else { throw BackupError("There is no computer \"\(replace)\". There are: \(names.joined(separator: ", "))") }
            repo = try connect(.continuing(c.id))
        }
        print(add ? "Added this Mac to \"\(repo.config.name)\". Its first backup is made with: turnback backup"
            : "Connected to \"\(repo.config.name)\": \(count(Int(try repo.summary().files), "file")).")
        show("Warnings (\(repo.warnings.count)):", repo.warnings, limit: 10)
    }
}

struct Password: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Change the password of an encrypted backup.")

    @OptionGroup var backup: BackupName

    func run() throws {
        let repo = try backup.open()
        let new = try Self.choose()
        try unlocking(repo) { try repo.changePassword(to: new) }
        print("Changed.")
    }

    /// Asks without showing what is typed. TURNBACK_PASSWORD is for scripts.
    static func ask(_ prompt: String) throws -> String {
        if let p = ProcessInfo.processInfo.environment["TURNBACK_PASSWORD"] { return p }
        var buffer = [CChar](repeating: 0, count: 1024)
        guard readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else { throw BackupError("No password was entered") }
        return String(cString: buffer)
    }

    static func choose() throws -> String {
        note("Choose a password. Without it, nobody can read this backup on another Mac, so keep it somewhere safe that isn't this Mac.")
        let first = try ask("New password: ")
        guard try ask("Again: ") == first else { throw BackupError("The passwords aren't the same") }
        return first
    }
}

struct Login: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Save the user name and password of the network drive, so TurnBackTime can connect to it by itself.")

    @OptionGroup var backup: BackupName
    @Option(help: "User name on the network drive. The one in use now if left out.") var user: String?

    func run() throws {
        let home = Home()
        var config = try backup.open().config
        guard var share = NetworkShare.containing(config.destination) ?? config.share else {
            throw BackupError("\(config.destination) isn't on a connected network drive. Connect it in Finder once, and try again")
        }
        if let user { share.user = user }
        guard let typed = readpass("Password of \(share.user) on \(share.host): ") else { throw BackupError("No password was entered") }
        let tested = try share.check(password: typed)
        try home.saveNetworkPassword(typed, for: share)
        config.share = share
        try home.save(config)
        print("Saved in the Keychain. TurnBackTime connects to \(share.address) when it isn't there.")
        if let other = share.otherUserConnected {
            print("It isn't used yet. \(other).")
        }
        if !tested {
            print("The password wasn't tested: this Mac is connected to \(share.host) already, and macOS doesn't check it then.")
        }
    }

    private func readpass(_ prompt: String) -> String? {
        if let p = ProcessInfo.processInfo.environment["TURNBACK_NETWORK_PASSWORD"] { return p }
        var buffer = [CChar](repeating: 0, count: 1024)
        return readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) == nil ? nil : String(cString: buffer)
    }
}

struct Delete: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Delete a backup with every version in it. Your own files stay.")

    @Argument(help: "The name of the backup.") var name: String
    @Flag(help: "Only make this Mac forget it, and leave the backup where it is.") var keepData = false
    @Flag(help: "Also delete the files of the other computers in it.") var allComputers = false
    @Flag(help: "Don't ask.") var yes = false

    func run() throws {
        let repo = try Repository(named: name)
        let waiting = try repo.summary().waiting
        if waiting > 0 && !yes {
            print("\(size(waiting)) of new versions is only on this Mac, waiting for the drive. That is deleted too.\nType the name of the backup to go on: ", terminator: "")
            guard readLine() == name else { throw BackupError("Nothing was deleted") }
        }
        if keepData {
            try repo.forget()
            print("Forgotten. The backup is still in \(repo.config.destination)")
            return
        }
        // Others can have joined since this Mac last looked, or one can have taken its place.
        if waiting == 0 {
            do { _ = try unlocking(repo) { try repo.lookForNew(log: note) } } catch {
                // After an interruption this may not be possible any more, and then it is still clear what to delete.
                guard allComputers else { throw error }
                note("\(error)")
            }
        }
        if !allComputers, let why = try repo.noPlace() {
            throw BackupError("\(why), so there is nothing of it to delete. To only make this Mac forget the backup: turnback delete \"\(name)\" --keep-data")
        }
        let others = try repo.others().map(\.name).joined(separator: ", ")
        if !others.isEmpty && !allComputers {
            if !yes {
                print("This deletes every version of this Mac's files. The files of \(others) stay. It can't be undone.\nType the name of the backup to go on: ", terminator: "")
                guard readLine() == name else { throw BackupError("Nothing was deleted") }
            }
            let left = try unlocking(repo) { try repo.leave(log: note) }
            print("Deleted.")
            show("Left alone, because TurnBackTime didn't make them:", left, limit: 20)
            return
        }
        if !yes {
            print("This deletes every version in \(repo.config.destination)\(others.isEmpty ? "" : ", also those of \(others)"). It can't be undone.\nType the name of the backup to go on: ", terminator: "")
            guard readLine() == name else { throw BackupError("Nothing was deleted") }
        }
        let left = try unlocking(repo) { try repo.deleteEverything(alsoOfOthers: allComputers) }
        print("Deleted.")
        show("Left alone, because TurnBackTime didn't make them:", left, limit: 20)
    }
}

struct Rebuild: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Load this Mac's catalog again from the backup.")

    @OptionGroup var backup: BackupName

    func run() throws {
        let repo = try backup.open()
        try unlocking(repo) { try repo.rebuild(log: note) }
        print("Done: \(count(Int(try repo.summary().files), "file")).")
        show("Warnings (\(repo.warnings.count)):", repo.warnings, limit: 10)
    }
}

struct Unlock: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Remove a lock left behind by another Mac. Make sure it isn't backing up.")

    @OptionGroup var backup: BackupName

    func run() throws {
        try backup.open().forceUnlock()
        print("Unlocked.")
    }
}
