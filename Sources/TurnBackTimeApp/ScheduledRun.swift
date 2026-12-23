import Foundation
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
        let failures = Scheduler.run(outdated: { inode(program) != original }, cancelled: { reason.value })
        withExtendedLifetime(sources) { for f in failures { notify(f) } }
        exit(0)
    }

    /// Which file this is. An update puts another one in its place.
    private static func inode(_ path: String) -> UInt64? {
        var s = stat()
        return stat(path, &s) == 0 ? s.st_ino : nil
    }

    private static func notify(_ failure: Scheduler.Failure) {
        let content = UNMutableNotificationContent()
        content.title = failure.title
        content.body = failure.message
        let done = DispatchSemaphore(value: 0)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: failure.backup, content: content, trigger: nil)) { _ in done.signal() }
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

    /// Turned on while any backup has a schedule.
    static func update(_ home: Home, needed: Bool) throws {
        guard applies(to: home) else { return }
        if needed {
            if state == .off { try service.register() }
            // Failures of a scheduled backup would otherwise go unseen.
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        } else if state != .off {
            try service.unregister()
        }
    }

    static func openSettings() { SMAppService.openSystemSettingsLoginItems() }
}
