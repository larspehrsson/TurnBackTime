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
    @State private var showsFiles = false

    var body: some View {
        let a = entry.activity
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
            if let r = a.run, r.newFiles + r.changedFiles + r.removedFiles > 0 {
                Button(showsFiles ? "Hide Files" : "Show Files") { showsFiles.toggle() }.buttonStyle(.link)
                if showsFiles { ChangesView(backup: backup, activity: a).frame(height: 260).border(.separator) }
            }
            if a.offline == true { Text("The drive wasn't there. What is new is kept on this Mac, and copied when the drive is back.") }
            if let n = a.waitingFiles {
                let paths = a.waitingPaths ?? []
                Text("\(Format.count(n, "file")) didn't fit on this Mac and \(n == 1 ? "waits" : "wait") for the drive\(paths.isEmpty ? "." : ":")")
                if !paths.isEmpty { Text(paths.joined(separator: "\n") + (n > paths.count ? "\nAnd \((n - paths.count).formatted()) more." : "")).textSelection(.enabled) }
            }
            ForEach(Array(a.warnings.enumerated()), id: \.offset) { Label($0.element, systemImage: "exclamationmark.triangle").textSelection(.enabled) }
            if !notAllowed.isEmpty {
                Button("Leave These Out…") { backup.leaveOut(notAllowed) }.disabled(backup.isBusy)
                    .help("Don't back up what macOS doesn't let TurnBackTime read, so that the warnings stop")
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Which state it was, whose, and where it went.
    static func describe(_ r: Activity.Restored) -> String {
        (r.backup.map { "From the backup of \(Format.dateInText($0))" } ?? "The newest version in the backup")
            + (r.computer.map { ", of “\($0)”" } ?? "") + (r.folder.map { ", restored to \(OverviewTab.short($0))" } ?? ", restored to where it was")
            + (r.overwrite ? ". This replaced files that were there." : ".")
    }

    private var notAllowed: [String] { entry.activity.restored != nil ? [] : Backup.notAllowed(in: entry.activity.warnings, backup.config) }

    private func row(_ a: String, _ aValue: String, _ b: String, _ bValue: String) -> some View {
        GridRow {
            Text(a).foregroundStyle(.secondary)
            Text(aValue).monospacedDigit().padding(.trailing, 40)
            Text(b).foregroundStyle(.secondary)
            Text(bValue).monospacedDigit()
        }
    }
}
