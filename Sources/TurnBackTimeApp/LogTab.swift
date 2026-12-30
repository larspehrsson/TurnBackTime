import SwiftUI
import TurnBackTimeCore

/// One line for every backup, cleanup and restore, newest first. A click shows what it did.
struct LogTab: View {
    @ObservedObject var backup: BackupModel
    @State var open: Set<LogEntry.ID> = []

    var body: some View {
        if backup.log.isEmpty {
            ContentUnavailableView("Nothing in the Log Yet", systemImage: "list.bullet", description: Text("Every backup, cleanup and restore gets a line here, with what it did."))
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    ForEach(LogDay.days(backup.log)) { day in
                        Section {
                            ForEach(day.entries) { entry in
                                LogRow(backup: backup, entry: entry, isOpen: Binding(get: { open.contains(entry.id) }, set: { if $0 { open.insert(entry.id) } else { open.remove(entry.id) } }))
                                Divider().padding(.leading, 18)
                            }
                        } header: {
                            Text(day.title).font(.headline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(EdgeInsets(top: 14, leading: 18, bottom: 6, trailing: 18))
                                .background(.background)
                        }
                    }
                }
                .padding(.bottom, 14)
            }
        }
    }
}

struct LogEntry: Identifiable {
    /// By when it started, so that a line stays open when a new one comes above it.
    struct ID: Hashable { var started: Date; var number: Int }

    var id: ID
    var activity: Activity

    /// What happened, in a few words.
    var summary: String {
        let a = activity
        if let c = a.cleanup { return Self.describe(c, a) }
        if let r = a.restored { return Self.describe(r, a) }
        if a.cause == .unreachable { return "No connection to the drive" }
        if a.cause == .busy { return "Waiting for another computer" }
        if !a.cancelled, let error = a.error { return error.split(separator: "\n").first.map(String.init) ?? "Failed" }
        var parts: [String] = []
        if a.run != nil {
            for kind in Change.Kind.allCases where a.count(kind) > 0 { parts.append("\(a.count(kind).formatted()) \(kind.title.lowercased())") }
            if parts.isEmpty && !a.cancelled { parts = ["Nothing new"] }
        }
        if a.cancelled { parts.insert("Stopped", at: 0) }
        if a.offline == true { parts.append("kept on this Mac") }
        if !a.warnings.isEmpty { parts.append(Format.count(a.warnings.count, "warning")) }
        return parts.isEmpty ? "Backed up" : parts.joined(separator: ", ")
    }

    private static func describe(_ c: Activity.Cleanup, _ a: Activity) -> String {
        if a.cancelled { return "Cleanup stopped, nothing was deleted" }
        if let error = a.error { return "Cleanup failed: \(error.split(separator: "\n").first ?? "")" }
        var parts = [c.versions == 0 ? "Cleaned up, no old versions to delete" : "Cleaned up, \(Format.count(Int(c.versions), "old version")) deleted"]
        if c.freed > 0 { parts.append("\(Format.size(c.freed)) freed") }
        if !a.warnings.isEmpty { parts.append(Format.count(a.warnings.count, "warning")) }
        return parts.joined(separator: ", ")
    }

    private static func describe(_ r: Activity.Restored, _ a: Activity) -> String {
        let what = r.items == 1 ? "“\((r.paths.first.map { $0 as NSString } ?? "").lastPathComponent)”" : Format.count(r.items, "item")
        if let error = a.error { return "Restoring \(what) failed: \(error.split(separator: "\n").first ?? "")" }
        var parts: [String]
        if r.files == 0, r.skipped + r.failed > 0 { parts = ["Nothing restored of \(what)"] } else {
            parts = ["Restored \(what)"]
            if r.items != 1 || r.files != 1 { parts.append(Format.count(r.files, "file")) }
        }
        if r.skipped > 0 { parts.append("\(r.skipped.formatted()) already there") }
        if r.failed > 0 { parts.append("\(r.failed.formatted()) failed") } else if !a.warnings.isEmpty { parts.append(Format.count(a.warnings.count, "warning")) }
        return parts.joined(separator: ", ")
    }

    var duration: TimeInterval { activity.finished.timeIntervalSince(activity.started) }
}

struct LogDay: Identifiable {
    /// Not simply the id of a line: SwiftUI leaves out that line then. The oldest one, because new
    /// ones come above it.
    struct ID: Hashable { var oldest: LogEntry.ID }

    var id: ID { ID(oldest: entries[entries.count - 1].id) }
    var title: String
    var entries: [LogEntry]

    static func days(_ activity: [Activity], calendar: Calendar = .current) -> [LogDay] {
        var days: [LogDay] = [], seen: [Date: Int] = [:]
        for a in activity {
            let entry = LogEntry(id: .init(started: a.started, number: seen[a.started, default: 0]), activity: a)
            seen[a.started, default: 0] += 1
            if let last = days.last?.entries.last, calendar.isDate(last.activity.finished, inSameDayAs: a.finished) {
                days[days.count - 1].entries.append(entry)
            } else {
                days.append(LogDay(title: Format.day(a.finished), entries: [entry]))
            }
        }
        return days
    }
}

private struct LogRow: View {
    var backup: BackupModel
    var entry: LogEntry
    @Binding var isOpen: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { isOpen.toggle() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary).rotationEffect(.degrees(isOpen ? 90 : 0))
                    StatusIcon(activity: entry.activity).frame(width: 20)
                    Text(Format.time(entry.activity.finished)).monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 42, alignment: .leading)
                    Text(entry.summary).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    if entry.activity.cleanup != nil || entry.activity.restored != nil {
                        if let r = entry.activity.restored, r.bytes > 0 { Text(Format.size(r.bytes)).monospacedDigit().foregroundStyle(.secondary).fixedSize() }
                        Text(Format.duration(entry.duration)).monospacedDigit().foregroundStyle(.secondary).fixedSize().frame(minWidth: 95, alignment: .trailing)
                    } else if let r = entry.activity.run {
                        if r.bytesStored > 0 { Text(Format.compressed(r.bytesRead, to: r.bytesStored)).monospacedDigit().foregroundStyle(.secondary).fixedSize() }
                        Text(Format.duration(entry.duration)).monospacedDigit().foregroundStyle(.secondary).fixedSize().frame(minWidth: 95, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen ? "Open" : "Closed")
            if isOpen { LogDetails(backup: backup, entry: entry).padding(EdgeInsets(top: 2, leading: 60, bottom: 14, trailing: 18)) }
        }
    }
}

struct LogDetails: View {
    @ObservedObject var backup: BackupModel
    var entry: LogEntry
    var hasFullDiskAccess = FullDiskAccess.isOn
    @State private var showsFiles = true
    @State private var tab: ChangesView.Tab?

    var body: some View {
        let a = entry.activity
        // A restore and a cleanup have warnings about other things.
        let (failures, others) = a.restored == nil && a.cleanup == nil ? Failure.sorted(from: a.warnings) : ([], a.warnings)
        let hasChanges = a.run.map { $0.newFiles + $0.changedFiles + $0.removedFiles > 0 } ?? false
        let initialTab: ChangesView.Tab = failures.isEmpty ? .all : .failed
        let shownTab = tab ?? initialTab
        VStack(alignment: .leading, spacing: 10) {
            if let error = a.error, !a.cancelled { Text(error).textSelection(.enabled) }
            if a.cleanup != nil, a.error == nil { Text("This deleted what no longer has to be kept by the settings under Cleanup, and made room in data files that were mostly unused.").foregroundStyle(.secondary) }
            if let r = a.restored {
                Text(r.paths.map(OverviewTab.short).joined(separator: "\n") + (r.items > r.paths.count ? "\nAnd \((r.items - r.paths.count).formatted()) more." : "")).textSelection(.enabled)
                if a.error == nil || r.files > 0 {
                    Text(Self.describe(r)).foregroundStyle(.secondary).textSelection(.enabled)
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                        row("Restored files", r.files.formatted(), "Size", Format.size(r.bytes))
                        row("Left alone", r.skipped.formatted(), "Duration", Format.duration(entry.duration))
                    }
                    .help("Files that were there already are left alone, unless you choose to replace them.")
                }
            }
            if let r = a.run {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                    row("New files", a.count(.new).formatted(), "Read", Format.size(r.bytesRead))
                    row("Changed files", a.count(.changed).formatted(), "Compressed to", Format.compressed(r.bytesRead, to: r.bytesStored))
                    let deleted = a.count(.deleted).formatted(), total = "\(r.totalFiles.formatted()) (\(Format.size(r.totalBytes)))"
                    let duration = Format.duration(entry.duration), speed = Format.speed(r.bytesRead, entry.duration)
                    if a.count(.renamed) > 0 {
                        row("Renamed files", a.count(.renamed).formatted(), "Duration", duration)
                        row("Deleted files", deleted, "Speed", speed)
                        row("Files in total", total, "", "")
                    } else {
                        row("Deleted files", deleted, "Duration", duration)
                        row("Files in total", total, "Speed", speed)
                    }
                }
                .help("“Compressed to” is what this backup added to the drive. What was there already isn't stored again.")
            }
            if hasChanges || !failures.isEmpty {
                Button(showsFiles ? "Hide Files" : "Show Files") {
                    if !showsFiles { tab = initialTab }
                    showsFiles.toggle()
                }
                .buttonStyle(.link)
                if showsFiles {
                    ChangesView(backup: backup, activity: a, tab: Binding(get: { shownTab }, set: { tab = $0 }))
                        .frame(height: 260).border(.separator)
                }
            }
            if a.offline == true { Text("The drive wasn't there. What is new is kept on this Mac, and copied when the drive is back.") }
            if let n = a.waitingFiles {
                let paths = a.waitingPaths ?? []
                Text("\(Format.count(n, "file")) didn't fit on this Mac and \(n == 1 ? "waits" : "wait") for the drive\(paths.isEmpty ? "." : ":")")
                if !paths.isEmpty { Text(paths.joined(separator: "\n") + (n > paths.count ? "\nAnd \((n - paths.count).formatted()) more." : "")).textSelection(.enabled) }
            }
            ForEach(Array(others.enumerated()), id: \.offset) { warning($0.element) }
            if !failures.isEmpty { failed(failures, shownTab: shownTab) }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func warning(_ text: String) -> some View { Label(text, systemImage: "exclamationmark.triangle").textSelection(.enabled) }

    /// What couldn't be read, or not well, and what the user can do about it.
    @ViewBuilder private func failed(_ failures: [Failure], shownTab: ChangesView.Tab) -> some View {
        if failures.count <= Self.fewFailures {
            ForEach(failures) { warning($0.warning) }
        } else {
            HStack(spacing: 10) {
                warning(Self.describe(failures))
                if !showsFiles || shownTab != .failed { Button("Show Them") { (tab, showsFiles) = (.failed, true) }.buttonStyle(.link) }
            }
        }
        let left = Backup.notAllowed(failures, backup.config), blocked = Self.blocked(failures, backup.config), needsAccess = blocked > 0 && !hasFullDiskAccess
        if needsAccess { Text(Self.hint(blocked, of: failures.count)) }
        if needsAccess || !left.isEmpty {
            HStack(spacing: 10) {
                if needsAccess { Button("Open Full Disk Access…") { FullDiskAccess.openSettings() }.help("Opens System Settings > Privacy & Security > Full Disk Access") }
                if !left.isEmpty {
                    Button("Leave These Out…") { backup.leaveOut(left) }.disabled(backup.isBusy)
                        .help("Don't back up what macOS doesn't let TurnBackTime read, so that the warnings stop")
                }
            }
        }
    }

    /// More than this only get one line. The list has them all.
    static let fewFailures = 5

    /// What Full Disk Access would add to the next backup, so not what is excluded by now.
    static func blocked(_ failures: [Failure], _ config: BackupConfig) -> Int {
        let left = config.leftOut(of: failures)
        return failures.count { $0.isProtected && !left.contains($0.id) }
    }

    static func hint(_ blocked: Int, of all: Int) -> String {
        "macOS only lets apps with Full Disk Access read \(blocked < all ? "\(blocked.formatted()) of these" : all == 1 ? "this" : "these"). Turn that on for TurnBackTime, and open the app again. The next backup then includes \(blocked == 1 ? "it" : "them")."
    }

    static func describe(_ failures: [Failure]) -> String {
        let changed = failures.count(where: \.isChanged), otherDisk = failures.count(where: \.isOtherDisk)
        let folders = failures.count { $0.isFolder && !$0.isOtherDisk }, files = failures.count - changed - otherDisk - folders
        let unread = [folders > 0 ? Format.count(folders, "folder") : nil, files > 0 ? Format.count(files, "file") : nil].compactMap { $0 }
        return [
            unread.isEmpty ? nil : unread.joined(separator: " and ") + " couldn't be read",
            otherDisk == 0 ? nil : "\(Format.count(otherDisk, "folder")) skipped because \(otherDisk == 1 ? "it is" : "they are") on another disk",
            changed == 0 ? nil : "\(Format.count(changed, "file")) changed while \(changed == 1 ? "it was" : "they were") being backed up. The next backup will read \(changed == 1 ? "it" : "them") again",
        ].compactMap { $0 }.joined(separator: ". ")
    }

    /// Which state it was, whose, and where it went.
    static func describe(_ r: Activity.Restored) -> String {
        (r.backup.map { "From the backup of \(Format.dateInText($0))" } ?? "The newest version in the backup")
            + (r.computer.map { ", of “\($0)”" } ?? "") + (r.folder.map { ", restored to \(OverviewTab.short($0))" } ?? ", restored to where it was")
            + (r.overwrite ? ". This replaced files that were there." : ".")
    }

    private func row(_ a: String, _ aValue: String, _ b: String, _ bValue: String) -> some View {
        GridRow {
            Text(a).foregroundStyle(.secondary)
            Text(aValue).monospacedDigit().padding(.trailing, 40)
            Text(b).foregroundStyle(.secondary)
            Text(bValue).monospacedDigit()
        }
    }
}
