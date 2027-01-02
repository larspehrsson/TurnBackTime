import SwiftUI
import TurnBackTimeCore

/// Backups to choose from: those of one day, or the days or months that have some.
struct MomentGroup {
    var title: String
    var groups: [MomentGroup] = []
    var runs: [RunInfo] = []

    func contains(_ moment: Moment) -> Bool {
        runs.contains { .run($0.id) == moment } || groups.contains { $0.contains(moment) }
    }

    /// The last week by day, the last twelve months by month, and what is older by year. Without
    /// what has no backups.
    static func all(_ runs: [RunInfo], now: Date = Date()) -> [[MomentGroup]] {
        let calendar = Calendar.current, today = calendar.startOfDay(for: now), month = start(.month, now)
        func add(_ n: Int, _ unit: Calendar.Component, _ date: Date) -> Date { calendar.date(byAdding: unit, value: n, to: date)! }
        let week = add(-6, .day, today), tomorrow = add(1, .day, today), year = add(-11, .month, month)
        var recent: [RunInfo] = [], later: [RunInfo] = [], old: [RunInfo] = []
        for run in runs {
            // A clock that was ahead can have made one in the future. That goes by month, which says the year.
            if run.finished >= week && run.finished < tomorrow { recent.append(run) } else if run.finished >= year { later.append(run) } else { old.append(run) }
        }
        return [
            split(recent, by: .day) { .init(title: Format.nearDay($0), runs: $1) },
            months(later, Format.monthAndYear),
            split(old, by: .year) { .init(title: Format.year($0), groups: months($1, Format.month)) },
        ].filter { !$0.isEmpty }
    }

    private static func months(_ runs: [RunInfo], _ title: (Date) -> String) -> [MomentGroup] {
        split(runs, by: .month) { .init(title: title($0), groups: split($1, by: .day) { .init(title: Format.dayOfMonth($0), runs: $1) }) }
    }

    /// Newest first. In one day they stay in the order in which they were made.
    private static func split(_ runs: [RunInfo], by unit: Calendar.Component, _ make: (Date, [RunInfo]) -> MomentGroup) -> [MomentGroup] {
        Dictionary(grouping: runs) { start(unit, $0.finished) }.sorted { $0.key > $1.key }.map { make($0.key, $0.value) }
    }

    private static func start(_ unit: Calendar.Component, _ date: Date) -> Date { Calendar.current.dateInterval(of: unit, for: date)!.start }
}

/// The menu with all backups. An AppKit one: SwiftUI's can't check the day and month that the chosen one is
/// in, and would make every item again at each change on screen. After a year there are thousands.
struct MomentMenu: NSViewRepresentable {
    static let everything = "Everything, also deleted files", newest = "Newest backup, without deleted files"

    var runs: [RunInfo]
    @Binding var moment: Moment
    var title: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        context.coordinator.button = button
        context.coordinator.menuNeedsUpdate(context.coordinator.menu)
        button.menu = context.coordinator.menu
        // The chosen one can be in a submenu, and the button only knows about its own items.
        let cell = button.cell as? NSPopUpButtonCell
        cell?.usesItemFromMenu = false
        cell?.altersStateOfSelectedItem = false
        button.setAccessibilityLabel("Show")
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.parent = self
        (button.cell as? NSPopUpButtonCell)?.menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        button.needsDisplay = true
    }

    /// As wide as the text in front of which it is, see `RecoveryTab.menu`.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        proposal.width.map { CGSize(width: $0, height: nsView.intrinsicContentSize.height) }
    }

    final class Coordinator: NSObject, NSMenuDelegate {
        var parent: MomentMenu
        weak var button: NSPopUpButton?
        let menu = NSMenu()

        init(_ parent: MomentMenu) {
            self.parent = parent
            super.init()
            menu.delegate = self
        }

        /// Each menu is only filled when it opens.
        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            if let group = (menu as? GroupMenu)?.group {
                add(group.groups, to: menu)
                for run in group.runs { add(Format.time(run.finished), .run(run.id), to: menu) }
                return
            }
            add(MomentMenu.everything, .everything, to: menu)
            if let newest = parent.runs.first { add(MomentMenu.newest, .run(newest.id), to: menu) }
            for groups in MomentGroup.all(parent.runs) {
                menu.addItem(.separator())
                add(groups, to: menu)
            }
            button?.select(menu.items.first { $0.state == .on })  // opens with this one at the button
        }

        private func add(_ title: String, _ moment: Moment, to menu: NSMenu) {
            let item = ActionItem(title) { [weak self] in self?.parent.moment = moment }
            item.state = parent.moment == moment ? .on : .off
            menu.addItem(item)
        }

        private func add(_ groups: [MomentGroup], to menu: NSMenu) {
            for group in groups {
                let item = NSMenuItem(title: group.title, action: nil, keyEquivalent: "")
                let sub = GroupMenu(group)
                sub.delegate = self
                item.submenu = sub
                item.state = group.contains(parent.moment) ? .on : .off
                menu.addItem(item)
            }
        }
    }

    private final class GroupMenu: NSMenu {
        let group: MomentGroup

        init(_ group: MomentGroup) {
            self.group = group
            super.init(title: group.title)
        }

        required init(coder: NSCoder) { fatalError("Not used") }
    }
}
