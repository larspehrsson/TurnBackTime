import SwiftUI
import TurnBackTimeCore
import UniformTypeIdentifiers

final class RecoveryNode: NSObject, Identifiable {
    let item: BrowseItem
    let path: String
    var children: [RecoveryNode]?
    /// For a folder everything in it, and nil until that is known.
    var size: Int64?
    var id: String { path }

    init(item: BrowseItem, path: String, size: Int64? = nil) {
        self.item = item
        self.path = path
        self.size = item.isFolder ? size : item.size
    }

    func request(_ moment: Moment) -> BackupModel.Request {
        if case .run(let id) = moment { return .init(path: path, selection: .run(id)) }
        return .init(path: path, selection: .latest)
    }
}

/// The files in the backup. An AppKit view, because SwiftUI's own trees get slow with folders
/// this large. It reads one folder at a time, when it is opened.
struct RecoveryTree: NSViewRepresentable {
    var backup: BackupModel
    var moment: Moment
    var search: String
    var generation: Int
    @Binding var selected: [RecoveryNode]
    var reveal: [String] = []
    var showVersions: (RecoveryNode) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let tree = NSOutlineView()
        for (id, title, width) in [("name", "Name", 300.0), ("modified", "Date Modified", 150), ("size", "Size", 80), ("versions", "Versions", 70), ("kind", "Kind", 130)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            column.minWidth = 60
            column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "name" || id == "kind")
            if id == "size" || id == "versions" { column.headerCell.alignment = .right }
            tree.addTableColumn(column)
        }
        tree.outlineTableColumn = tree.tableColumns[0]
        tree.usesAlternatingRowBackgroundColors = true
        tree.allowsMultipleSelection = true
        tree.style = .fullWidth
        tree.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tree.rowHeight = 24
        tree.dataSource = context.coordinator
        tree.delegate = context.coordinator
        tree.target = context.coordinator
        tree.doubleAction = #selector(Coordinator.doubleClicked)
        let menu = NSMenu()
        menu.delegate = context.coordinator
        menu.autoenablesItems = false
        tree.menu = menu
        tree.setAccessibilityLabel("Files in the backup")
        context.coordinator.tree = tree
        let scroll = NSScrollView()
        scroll.documentView = tree
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        context.coordinator.reload()
        revealIfAsked(context.coordinator)
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        let old = context.coordinator.parent
        context.coordinator.parent = self
        if old.moment != moment || old.search != search {
            context.coordinator.reload()
        } else if old.generation != generation {
            context.coordinator.keepingPlace { context.coordinator.reload() }
        }
        revealIfAsked(context.coordinator)
    }

    private func revealIfAsked(_ coordinator: Coordinator) {
        // The search field and the moment are cleared first, or it may not be in the tree.
        guard !reveal.isEmpty, search.isEmpty, moment == .everything else { return }
        let paths = reveal
        DispatchQueue.main.async {
            guard backup.reveal == paths else { return }
            backup.reveal = []
            coordinator.reveal(paths)
        }
    }

    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        var parent: RecoveryTree
        weak var tree: NSOutlineView?
        private var top: [RecoveryNode] = []
        private var opened: Set<String>?
        private var sizes: [Int64: Int64]?
        /// What the sizes are of, or will be when they are there.
        private var measured: (moment: Moment, generation: Int)?

        init(_ parent: RecoveryTree) { self.parent = parent }

        // MARK: Contents

        func reload() {
            guard let tree else { return }
            measure()
            if !parent.search.isEmpty {
                let hits = (try? parent.backup.browsed.search(parent.search, at: parent.moment)) ?? []
                top = sort(hits.map { node($0.item, $0.path) })
                tree.reloadData()
            } else {
                top = load(nil, "/")
                tree.reloadData()
                if opened == nil {
                    // Start with the sources in view, instead of just "Users".
                    let sources = parent.backup.browsed.shownSources
                    opened = Set(sources.flatMap { source -> [String] in
                        let only = sources.count == 1
                        var all: [String] = [], p = only ? source : (source as NSString).deletingLastPathComponent
                        while p != "/" { all.append(p); p = (p as NSString).deletingLastPathComponent }
                        return all
                    })
                }
                reopen(top)
            }
            selectionChanged()
        }

        /// Selects the same files again after a change, with the same ones in view.
        func keepingPlace(_ change: () -> Void) {
            guard let tree, let clip = tree.enclosingScrollView?.contentView else { return change() }
            func path(_ row: Int) -> String? { (tree.item(atRow: row) as? RecoveryNode)?.path }
            let selected = Set(tree.selectedRowIndexes.compactMap(path)), first = tree.rows(in: tree.visibleRect).location
            let place = clip.bounds.origin, top = path(first), above = place.y - tree.rect(ofRow: first).minY
            change()
            let rows = (0..<tree.numberOfRows).map(path)
            tree.selectRowIndexes(IndexSet(rows.indices.filter { rows[$0].map(selected.contains) == true }), byExtendingSelection: false)
            let row = top.flatMap { rows.firstIndex(of: $0) }
            clip.scroll(to: NSPoint(x: place.x, y: row.map { tree.rect(ofRow: $0).minY + above } ?? place.y))
            tree.enclosingScrollView?.reflectScrolledClipView(clip)
            selectionChanged()
        }

        private func node(_ item: BrowseItem, _ path: String) -> RecoveryNode {
            RecoveryNode(item: item, path: path, size: sizes.map { $0[item.node] ?? 0 })
        }

        /// Looks up how much is in the folders, and shows it as soon as that is known.
        private func measure() {
            let moment = parent.moment, generation = parent.backup.generation
            if let measured, measured == (moment, generation) { return }
            if measured?.moment != moment { sizes = nil }  // after a backup, the old ones are close
            measured = (moment, generation)
            var isNow = true
            parent.backup.folderSizes(at: moment) { [weak self] sizes in
                guard let self, let measured = self.measured, measured == (moment, generation) else { return }
                self.sizes = sizes
                if !isNow { self.showSizes() }
            }
            isNow = false
        }

        private func showSizes() {
            guard let tree else { return }
            let selected = tree.selectedRowIndexes.compactMap { tree.item(atRow: $0) }
            let isSorted = tree.sortDescriptors.first?.key == "size"
            func update(_ nodes: [RecoveryNode]) -> [RecoveryNode] {
                for n in nodes {
                    if n.item.isFolder { n.size = sizes?[n.item.node] ?? 0 }
                    n.children = n.children.map(update)
                }
                return isSorted ? sort(nodes) : nodes
            }
            top = update(top)
            // The same folders, so what is open stays open.
            tree.reloadData()
            tree.selectRowIndexes(IndexSet(selected.map { tree.row(forItem: $0) }.filter { $0 >= 0 }), byExtendingSelection: false)
        }

        /// Opens the folders that lead to these, and selects them.
        func reveal(_ paths: [String]) {
            guard let tree else { return }
            var rows = IndexSet()
            var found: [RecoveryNode] = []
            for path in paths {
                var parent: RecoveryNode?
                for name in path.split(separator: "/").map(String.init) {
                    if let parent { tree.expandItem(parent) }
                    guard let next = children(parent).first(where: { $0.item.name == name }) else { parent = nil; break }
                    parent = next
                }
                if let parent { found.append(parent) }
            }
            // Only now, because opening a folder moves the rows below it.
            for node in found where tree.row(forItem: node) >= 0 { rows.insert(tree.row(forItem: node)) }
            if found.count == 1, found[0].item.isFolder { tree.expandItem(found[0]) }
            tree.selectRowIndexes(rows, byExtendingSelection: false)
            if let first = rows.first { tree.scrollRowToVisible(min(first + 8, tree.numberOfRows - 1)); tree.scrollRowToVisible(first) }
            selectionChanged()
        }

        private func reopen(_ nodes: [RecoveryNode]) {
            for n in nodes where opened?.contains(n.path) == true {
                tree?.expandItem(n)
                reopen(n.children ?? [])
            }
        }

        private func load(_ node: Int64?, _ path: String) -> [RecoveryNode] {
            let items = (try? parent.backup.browsed.children(of: node, at: parent.moment)) ?? []
            return sort(items.map { self.node($0, (path as NSString).appendingPathComponent($0.name)) })
        }

        private func children(_ item: Any?) -> [RecoveryNode] {
            guard let node = item as? RecoveryNode else { return top }
            if node.children == nil { node.children = node.item.isFolder ? load(node.item.node, node.path) : [] }
            return node.children!
        }

        private func sort(_ nodes: [RecoveryNode]) -> [RecoveryNode] { Self.sort(nodes, by: tree?.sortDescriptors.first) }

        /// Folders come before files, whichever column is chosen and in both directions.
        static func sort(_ nodes: [RecoveryNode], by order: NSSortDescriptor?) -> [RecoveryNode] {
            let up = order?.ascending ?? true
            func byName(_ a: RecoveryNode, _ b: RecoveryNode) -> ComparisonResult { a.item.name.localizedStandardCompare(b.item.name) }
            return nodes.sorted { a, b in
                if a.item.isFolder != b.item.isFolder { return a.item.isFolder }
                let r: ComparisonResult
                switch order?.key {
                case "modified": r = compare(a.item.modified ?? .distantPast, b.item.modified ?? .distantPast)
                case "size": r = compare(a.size ?? 0, b.size ?? 0)
                case "versions": r = compare(a.item.versions, b.item.versions)
                case "kind": r = Self.kind(a.item).localizedStandardCompare(Self.kind(b.item))
                default: r = byName(a, b)
                }
                if r == .orderedSame { return byName(a, b) == .orderedAscending }
                return (r == .orderedAscending) == up
            }
        }

        private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult { a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame }

        func outlineView(_ v: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(item).count }
        func outlineView(_ v: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(item)[index] }
        func outlineView(_ v: NSOutlineView, isItemExpandable item: Any) -> Bool { parent.search.isEmpty && (item as! RecoveryNode).item.isFolder }
        func outlineView(_ v: NSOutlineView, sortDescriptorsDidChange old: [NSSortDescriptor]) { reload() }

        func outlineViewItemDidExpand(_ n: Notification) { if let node = n.userInfo?["NSObject"] as? RecoveryNode { opened?.insert(node.path) } }
        func outlineViewItemDidCollapse(_ n: Notification) { if let node = n.userInfo?["NSObject"] as? RecoveryNode { opened?.remove(node.path) } }
        func outlineViewSelectionDidChange(_ n: Notification) { selectionChanged() }

        private func selectionChanged() {
            guard let tree else { return }
            let nodes = tree.selectedRowIndexes.compactMap { tree.item(atRow: $0) as? RecoveryNode }
            DispatchQueue.main.async { if self.parent.selected != nodes { self.parent.selected = nodes } }
        }

        // MARK: Rows

        func outlineView(_ v: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
            guard let column, let node = item as? RecoveryNode else { return nil }
            let cell = v.makeView(withIdentifier: column.identifier, owner: nil) as? NSTableCellView ?? Self.makeCell(column.identifier)
            let i = node.item
            var text = ""
            switch column.identifier.rawValue {
            case "name":
                text = parent.search.isEmpty ? i.name : node.path
                if i.isDeleted { text += " (deleted)" }
                cell.imageView?.image = Self.icon(i)
                cell.imageView?.alphaValue = i.isDeleted ? 0.5 : 1
            case "modified": text = i.modified.map(Format.date) ?? "–"
            case "size": text = node.size.map(Format.size) ?? "–"
            case "versions": text = i.isFolder ? "–" : i.versions.formatted()
            default: text = Self.kind(i)
            }
            cell.textField?.stringValue = text
            cell.textField?.textColor = i.isDeleted || column.identifier.rawValue != "name" ? .secondaryLabelColor : .labelColor
            switch column.identifier.rawValue {
            case "name": cell.toolTip = node.path
            case "size" where i.isFolder && !i.isDeleted && parent.moment == .everything: cell.toolTip = "Everything in this folder, without deleted files"
            default: cell.toolTip = nil
            }
            return cell
        }

        private static func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = id
            let text = NSTextField(labelWithString: "")
            text.lineBreakMode = .byTruncatingMiddle
            text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text)
            cell.textField = text
            var leading = text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2)
            if id.rawValue == "name" {
                let image = NSImageView()
                image.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(image)
                cell.imageView = image
                NSLayoutConstraint.activate([
                    image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    image.widthAnchor.constraint(equalToConstant: 16), image.heightAnchor.constraint(equalToConstant: 16),
                ])
                leading = text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6)
            }
            if id.rawValue == "size" || id.rawValue == "versions" {
                text.alignment = .right
                text.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            }
            NSLayoutConstraint.activate([leading, text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                                         text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }

        private static func type(_ i: BrowseItem) -> UTType { i.isFolder ? .folder : UTType(filenameExtension: (i.name as NSString).pathExtension) ?? .data }
        private static func icon(_ i: BrowseItem) -> NSImage { NSWorkspace.shared.icon(for: type(i)) }
        private static func kind(_ i: BrowseItem) -> String {
            if i.isLink { return "Link" }
            if i.isFolder { return "Folder" }
            return (i.name as NSString).pathExtension.isEmpty ? "File" : type(i).localizedDescription ?? "File"
        }

        // MARK: Right-click and double-click

        @objc func doubleClicked() {
            guard let tree, let node = tree.item(atRow: tree.clickedRow) as? RecoveryNode else { return }
            if node.item.isFolder {
                if tree.isItemExpanded(node) { tree.collapseItem(node) } else { tree.expandItem(node) }
            } else { parent.showVersions(node) }
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            parent.backup.checkDrive()  // for the next time; a menu can't wait
            guard let tree, tree.clickedRow >= 0, let node = tree.item(atRow: tree.clickedRow) as? RecoveryNode else { return }
            // As in Finder, so that you see afterwards which one it was.
            if !tree.isRowSelected(tree.clickedRow) { tree.selectRowIndexes([tree.clickedRow], byExtendingSelection: false) }
            fill(menu, for: node)
        }

        /// A file's versions are listed right in the menu, each with what can be done with it.
        func fill(_ menu: NSMenu, for node: RecoveryNode) {
            let backup = parent.backup, moment = parent.moment, enabled = !backup.isBusy
            func add(_ title: String, to menu: NSMenu, enabled: Bool = enabled, _ action: @escaping () -> Void) {
                let item = ActionItem(title, action)
                item.isEnabled = enabled
                menu.addItem(item)
            }
            // What still exists would only be backed up again.
            func addPurge() {
                guard node.item.isDeleted, backup.viewing == nil else { return }
                menu.addItem(.separator())
                add("Delete from Backup…", to: menu) { backup.purge(node.path, isFolder: node.item.isFolder) }
            }
            func addExclude() {
                guard !node.item.isDeleted, backup.canExclude(node.path, isFolder: node.item.isFolder),
                    moment == .everything || backup.repo.present(at: node.path) != nil else { return }
                menu.addItem(.separator())
                add("Exclude from Backup", to: menu) { backup.exclude(node.path, isFolder: node.item.isFolder) }
            }
            guard !node.item.isFolder else {
                if backup.viewing == nil { add("Recover Folder", to: menu) { backup.restore([node.request(moment)], elsewhere: false) } }
                add("Recover Folder To…", to: menu) { backup.restore([node.request(moment)], elsewhere: true) }
                addExclude()
                addPurge()
                return
            }
            let versions = (try? backup.browsed.versions(of: node.path)) ?? []
            let canCompare = backup.canCompare(node.path), compare = backup.viewing == nil ? "Compare with Current File" : "Compare with This Mac's File"
            menu.addItem(.sectionHeader(title: Format.count(versions.count, "Version")))
            for v in versions.prefix(12) {
                let state = (v.isCurrent ? "  –  current" : v.id == versions.first?.id ? "  –  deleted" : "")
                    + (backup.isAway == true ? v.isOnThisMac ? "  –  on this Mac" : "  –  on the drive, not connected" : "")
                let item = NSMenuItem(title: "\(Format.date(v.modified))  –  \(Format.size(v.size))\(state)", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                sub.autoenablesItems = false
                if backup.viewing == nil { add("Recover", to: sub) { backup.restore([.init(path: node.path, selection: .version(v.id))], elsewhere: false) } }
                add("Recover To…", to: sub) { backup.restore([.init(path: node.path, selection: .version(v.id))], elsewhere: true) }
                add("Open a Copy", to: sub) { backup.openCopy(of: node.path, version: v.id) }
                if canCompare { add(compare, to: sub) { backup.compare(node.path, version: v) } }
                item.submenu = sub
                menu.addItem(item)
            }
            menu.addItem(.separator())
            add("Show All Versions…", to: menu, enabled: true) { self.parent.showVersions(node) }
            addExclude()
            addPurge()
        }
    }
}

private final class ActionItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(chosen), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("Not used") }

    // After the menu has closed, since this can open a dialog.
    @objc private func chosen() { DispatchQueue.main.async(execute: run) }
}
