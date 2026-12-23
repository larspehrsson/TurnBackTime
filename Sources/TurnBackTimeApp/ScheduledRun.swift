import AppKit
import ServiceManagement
import TurnBackTimeCore
import UserNotifications

/// What macOS runs every five minutes, without a window.
enum ScheduledRun {
    static func main() {
        let reason = Reason()
        // The app asks with SIGINT when the user clicks Stop. macOS sends SIGTERM at logout.
        let sources = [(SIGINT, Activity.Cause.stopped), (SIGTERM, .interrupted)].map { number, cause in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { reason.set(cause) }
            source.resume()
            return source
        }
        let program = Bundle.main.executablePath ?? "", original = inode(program)
        var solved: [String] = []
        let notices = Scheduler.run(outdated: { inode(program) != original }, cancelled: { reason.value }, solved: { solved += $0 })
        withExtendedLifetime(sources) {
            if !solved.isEmpty { takeBack(solved) }
            for n in notices { notify(n) }
        }
        exit(0)
    }

    /// Which file this is. An update puts another one in its place.
    private static func inode(_ path: String) -> UInt64? {
        var s = stat()
        return stat(path, &s) == 0 ? s.st_ino : nil
    }

    private static func notify(_ notice: Notice) {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.message
        let done = DispatchSemaphore(value: 0)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: notice.id, content: content, trigger: nil)) { _ in done.signal() }
        _ = done.wait(timeout: .now() + 5)
    }

    private static func takeBack(_ ids: [String]) {
        let center = UNUserNotificationCenter.current(), done = DispatchSemaphore(value: 0)
        center.removeDeliveredNotifications(withIdentifiers: ids)
        // That doesn't say when it is done, and this process ends soon. The answer to this comes after it.
        center.getDeliveredNotifications { _ in done.signal() }
        _ = done.wait(timeout: .now() + 5)
    }

    private final class Reason: @unchecked Sendable {
        private let lock = NSLock()
        private var cause: Activity.Cause?
        var value: Activity.Cause? { lock.withLock { cause } }
        func set(_ new: Activity.Cause) { lock.withLock { cause = cause ?? new } }
    }
}

/// Registers the schedule with macOS, which shows it under Login Items & Extensions.
enum ScheduleAgent {
    static let plist = "com.larspehrsson.turnbacktime.schedule.plist"
    private static var service: SMAppService { .agent(plistName: plist) }

    enum State { case on, off, needsApproval }

    /// Only the real app with the real settings has one, not tests.
    static func applies(to home: Home) -> Bool { home.isStandard && Bundle.main.bundleIdentifier == "com.larspehrsson.turnbacktime" }

    static var state: State {
        switch service.status {
        case .enabled: .on
        case .requiresApproval: .needsApproval
        default: .off
        }
    }

    /// Turned on while any backup has a schedule, or reminds the user when there is none.
    static func update(_ home: Home, needed: Bool, answered: @escaping () -> Void = {}) throws {
        guard applies(to: home) else { return }
        if needed {
            if state == .off { try service.register() }
            // Problems would otherwise go unseen.
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in DispatchQueue.main.async(execute: answered) }
        } else if state != .off {
            try service.unregister()
        }
    }

    static func openSettings() { SMAppService.openSystemSettingsLoginItems() }

    static func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)").map { _ = NSWorkspace.shared.open($0) }
    }
}

/// What macOS has turned off, so that the user wouldn't hear about problems.
struct Blocked: Equatable {
    var background = false
    var notifications = false

    static func look(_ home: Home, then: @escaping (Blocked) -> Void) {
        guard ScheduleAgent.applies(to: home) else { return }
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let off = s.authorizationStatus == .denied || s.authorizationStatus == .notDetermined || (s.alertSetting == .disabled && s.notificationCenterSetting == .disabled)
            DispatchQueue.main.async { then(Blocked(background: ScheduleAgent.state != .on, notifications: off)) }
        }
    }
}
