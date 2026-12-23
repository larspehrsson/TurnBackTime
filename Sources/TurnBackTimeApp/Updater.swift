import Combine
import Sparkle
import SwiftUI

/// Updates from the "latest" release on GitHub, with Sparkle. Info.plist says where to look, and
/// has the public key that an update must be signed with.
final class Updater: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = Updater()

    @Published private(set) var canCheck = false
    /// Whether this process is in the middle of a backup or restore.
    var isBusy: () -> Bool = { false }

    private var controller: SPUStandardUpdaterController?
    private var watching: AnyCancellable?
    private var waiting: Timer?

    /// Only in the real app: tests have no Info.plist, and the schedule runs without this.
    func start() {
        guard controller == nil, Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        let c = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        controller = c
        watching = c.updater.publisher(for: \.canCheckForUpdates).receive(on: DispatchQueue.main).sink { [weak self] in self?.canCheck = $0 }
    }

    func check() { controller?.checkForUpdates(nil) }

    var checksByItself: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { objectWillChange.send(); controller?.updater.automaticallyChecksForUpdates = newValue }
    }

    var installsByItself: Bool {
        get { controller?.updater.automaticallyDownloadsUpdates ?? false }
        set { objectWillChange.send(); controller?.updater.automaticallyDownloadsUpdates = newValue }
    }

    /// An update never interrupts a backup or restore: it waits until that is done.
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock install: @escaping () -> Void) -> Bool {
        postpone(install)
    }

    func postpone(every seconds: TimeInterval = 2, _ install: @escaping () -> Void) -> Bool {
        guard isBusy() else { return false }
        waiting?.invalidate()
        waiting = Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { [weak self] timer in
            guard let self, !self.isBusy() else { return }
            timer.invalidate()
            install()
        }
        return true
    }
}

struct UpdateSettings: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        Form {
            Toggle("Check for updates automatically", isOn: $updater.checksByItself)
            Toggle("Install updates automatically", isOn: $updater.installsByItself).disabled(!updater.checksByItself)
            LabeledContent("Version \(Self.version)") { Button("Check Now") { updater.check() }.disabled(!updater.canCheck) }
            Text("TurnBackTime looks for updates while its window is open. An update waits until a backup or restore is done.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }

    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–" }
}
