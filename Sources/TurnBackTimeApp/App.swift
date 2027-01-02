import SwiftUI
import TurnBackTimeCore

@main
enum Main {
    static func main() {
        // macOS starts the app this way for the schedule: no window and no icon in the Dock. It
        // is the app itself and not a helper, so that it has the same permissions and keys.
        if CommandLine.arguments.contains("--scheduled") { ScheduledRun.main() } else { TurnBackTimeApp.main() }
    }
}

struct TurnBackTimeApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("TurnBackTime", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 940, minHeight: 540)
                .onAppear { delegate.model = model }
        }
        .defaultSize(width: 1150, height: 740)
        .commands {
            CommandGroup(after: .appInfo) { CheckForUpdates() }
            CommandGroup(replacing: .newItem) {
                Button("Add Backup…") { model.sheet = .add }.keyboardShortcut("n")
                Button("Use Existing Backup…") { model.sheet = .existing(nil) }
                Divider()
                Button("Delete Backup…") { model.selected.map(model.delete) }.disabled(model.selected == nil)
            }
        }
        Settings { SettingsWindow() }
    }
}

private struct CheckForUpdates: View {
    @ObservedObject private var updater = Updater.shared
    var body: some View { Button("Check for Updates…") { updater.check() }.disabled(!updater.canCheck) }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel? { didSet { runWaiting() } }
    private var waiting: [(AppModel) -> Void] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        DispatchQueue.global(qos: .utility).async { BackupModel.removeOldCopies() }
        // After an update, macOS otherwise keeps to what the old version said about the actions in Finder.
        NSUpdateDynamicServices()
        Updater.shared.isBusy = { [weak self] in self?.isBusy ?? false }
        Updater.shared.start()
    }

    /// Not when the backup runs in another process, which goes on without us.
    private var isBusy: Bool { model?.backups.contains { $0.isBusy && !$0.isElsewhere } ?? false }

    /// Finder can start the app with something to do, before there is a window.
    func whenReady(_ action: @escaping (AppModel) -> Void) {
        waiting.append(action)
        runWaiting()
    }

    private func runWaiting() {
        guard let model else { return }
        let actions = waiting
        waiting = []
        DispatchQueue.main.async { for action in actions { action(model) } }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard isBusy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "A backup or restore is still running."
        alert.informativeText = "A backup that is stopped continues where it was the next time."
        alert.addButton(withTitle: "Keep Running")
        alert.addButton(withTitle: "Quit")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
}

enum Format {
    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    /// How much smaller it became, in percent. 0 if it didn't: a little data can take more than it saves.
    private static func saved(_ bytes: Int64, _ stored: Int64) -> Int {
        bytes > 0 ? min(99, max(0, Int((100 * Double(bytes - stored) / Double(bytes)).rounded()))) : 0
    }

    static func compressed(_ bytes: Int64, to stored: Int64) -> String {
        let saved = saved(bytes, stored)
        return size(stored) + (saved > 0 ? " (−\(saved)%)" : "")
    }

    /// What a running backup has done so far, with the most important part last.
    static func progress(_ r: BackupReport) -> [String] {
        let checked = count(r.filesSeen, "file") + " checked"
        if r.bytesRead == 0 { return [checked] }
        if saved(r.bytesRead, r.bytesStored) == 0 { return [checked, "\(size(r.bytesRead)) read, \(size(r.bytesStored)) stored"] }
        return [checked, "\(size(r.bytesRead)) compressed to \(compressed(r.bytesRead, to: r.bytesStored))"]
    }

    private static func formatter(_ date: DateFormatter.Style, _ time: DateFormatter.Style) -> DateFormatter {
        let f = DateFormatter()
        f.dateStyle = date
        f.timeStyle = time
        f.doesRelativeDateFormatting = true
        return f
    }
    private static let both = formatter(.medium, .short), onlyDay = formatter(.full, .none), onlyTime = formatter(.none, .short), shortDay = formatter(.medium, .none)

    static func date(_ date: Date) -> String { both.string(from: date) }
    /// Not at the start of a line.
    static func dateInText(_ date: Date) -> String { inText(Self.date(date)) }
    static func dayInText(_ date: Date) -> String { inText(shortDay.string(from: date)) }
    private static func inText(_ date: String) -> String { date.replacingOccurrences(of: "Today", with: "today").replacingOccurrences(of: "Yesterday", with: "yesterday") }
    static func day(_ date: Date) -> String { onlyDay.string(from: date) }
    static func time(_ date: Date) -> String { onlyTime.string(from: date) }

    /// With the parts in the order that the user's region has them in.
    private static func formatter(_ parts: String) -> DateFormatter {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate(parts)
        return f
    }
    private static let dayAndMonth = formatter("EEEEdMMMM"), weekdayAndDay = formatter("EEEEd"), monthYear = formatter("MMMMyyyy"), onlyMonth = formatter("LLLL"), onlyYear = formatter("yyyy")

    /// A day so close that the year is clear.
    static func nearDay(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) || Calendar.current.isDateInYesterday(date) ? day(date) : dayAndMonth.string(from: date)
    }
    static func dayOfMonth(_ date: Date) -> String { weekdayAndDay.string(from: date) }
    static func monthAndYear(_ date: Date) -> String { monthYear.string(from: date) }
    static func month(_ date: Date) -> String { onlyMonth.string(from: date) }
    static func year(_ date: Date) -> String { onlyYear.string(from: date) }

    static func duration(_ seconds: TimeInterval) -> String {
        if seconds < 1 { return "less than 1s" }
        return Duration.seconds(Int(seconds.rounded())).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
    }

    static func speed(_ bytes: Int64, _ seconds: TimeInterval) -> String {
        guard seconds >= 0.5, bytes > 0 else { return "–" }
        return size(Int64(Double(bytes) / seconds)) + "/s"
    }

    static func count(_ n: Int, _ one: String, _ many: String? = nil) -> String { "\(n.formatted()) \(n == 1 ? one : many ?? one + "s")" }
}
