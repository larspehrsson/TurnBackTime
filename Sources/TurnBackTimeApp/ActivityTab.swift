import SwiftUI
import TurnBackTimeCore

struct ActivityTab: View {
    @ObservedObject var backup: BackupModel

    var body: some View {
        if backup.activity.isEmpty {
            ContentUnavailableView("No Activity Yet", systemImage: "clock", description: Text("Every backup shows up here, with what it did."))
        } else {
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(Array(backup.activity.enumerated()), id: \.offset) { ActivityCard(activity: $0.element) }
                }
                .padding(20)
            }
        }
    }
}

struct ActivityCard: View {
    var activity: Activity
    @State private var showWarnings = false

    private var duration: TimeInterval { activity.finished.timeIntervalSince(activity.started) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                StatusIcon(activity: activity).font(.title3)
                Text(title).foregroundStyle(.secondary) + Text(" ") + Text(Format.date(activity.finished))
                Spacer()
            }
            if let error = activity.error, !activity.cancelled { Text(error).textSelection(.enabled) }
            if let r = activity.run {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                    GridRow { ForEach(columns(r), id: \.0) { Text($0.0).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) } }
                    GridRow { ForEach(columns(r), id: \.0) { Text($0.1).monospacedDigit().fixedSize() } }
                }
                .help("“Compressed to” is what this backup added to the drive. What was there already isn't stored again.")
            }
            if activity.offline == true {
                Text("The drive wasn't there. What is new is kept on this Mac, and copied when the drive is back.").font(.callout).foregroundStyle(.secondary)
            }
            if let n = activity.waitingFiles {
                Text("\(Format.count(n, "file")) didn't fit on this Mac and \(n == 1 ? "waits" : "wait") for the drive.").font(.callout)
            }
            if !activity.warnings.isEmpty {
                DisclosureGroup(Format.count(activity.warnings.count, "warning"), isExpanded: $showWarnings) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(activity.warnings.enumerated()), id: \.offset) { Text($0.element).font(.callout).textSelection(.enabled) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
    }

    private var title: String {
        activity.cause == .unreachable ? "Waiting for the drive since" : activity.cause == .busy ? "Waiting for another computer since" : activity.cancelled ? "Stopped" : activity.error != nil ? "Failed" : activity.offline == true ? "Backed up on this Mac" : "Backed up"
    }

    private func columns(_ r: RunInfo) -> [(String, String)] {
        [("New", r.newFiles.formatted()), ("Changed", r.changedFiles.formatted()), ("Deleted", r.removedFiles.formatted()),
         ("Read", Format.size(r.bytesRead)), ("Compressed to", Format.compressed(r.bytesRead, to: r.bytesStored)), ("Speed", Format.speed(r.bytesRead, duration)),
         ("Time spent", Format.duration(duration)), ("Data to recover", Format.size(r.totalBytes))]
    }
}
