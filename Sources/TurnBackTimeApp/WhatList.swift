import SwiftUI
import TurnBackTimeCore

/// The chosen folders with how much of each is in the backup. They open to show what is in them.
/// Rows of the page itself and not a tree of its own, which would scroll inside a page that scrolls.
struct WhatList: View {
    var lines: [Line]
    @Binding var open: Open

    /// Which folders are open, and in which ones the small folders are shown too.
    struct Open: Equatable {
        var folders: Set<String> = []
        var complete: Set<String> = []
    }

    struct Line: Identifiable, Equatable {
        enum Kind: Equatable { case folder(canOpen: Bool), files, more, left, new }
        var id: String
        var title: String
        var depth: Int
        var kind: Kind
        var size: Int64?
    }

    var body: some View { ForEach(lines) { row($0) } }

    /// What the lines depend on, so that the catalog isn't read again for everything that changes during a backup.
    struct Input: Equatable {
        /// Goes up when there are new sizes.
        var measured: Int
        var generation: Int
        var sources: [String]
        var left: [String]
        var open: Open
    }

    @ViewBuilder private func row(_ line: Line) -> some View {
        let isOpen = open.folders.contains(line.id)
        HStack(spacing: 7) {
            Group { if line.kind == .folder(canOpen: true) { Image(systemName: "chevron.right").rotationEffect(.degrees(isOpen ? 90 : 0)) } else { Color.clear } }
                .font(.caption.bold()).foregroundStyle(.tertiary).frame(width: 10, height: 10)
            switch line.kind {
            case .files: Image(systemName: "doc.on.doc").foregroundStyle(.secondary).frame(width: 18)
            case .more: Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 18)
            default: Image(nsImage: NSWorkspace.shared.icon(forFile: line.id)).resizable().frame(width: 18, height: 18).opacity(line.kind == .left ? 0.4 : 1)
            }
            Text(line.title).lineLimit(1).truncationMode(.middle).foregroundStyle(line.kind.isFolder || line.kind == .new ? .primary : .secondary)
            Spacer(minLength: 12)
            Group {
                switch line.kind {
                case .left: Text("Not included")
                case .new: Text("Not backed up yet")
                default: Text(line.size.map(Format.size) ?? "").monospacedDigit()
                }
            }
            .foregroundStyle(.secondary)
        }
        .padding(.leading, CGFloat(line.depth) * 18)
        .contentShape(Rectangle())
        .onTapGesture {
            switch line.kind {
            case .folder(canOpen: true): if isOpen { open.folders.remove(line.id) } else { open.folders.insert(line.id) }
            case .more: open.complete.insert((line.id as NSString).deletingLastPathComponent)
            default: break
            }
        }
        .help(line.kind.isFolder ? line.id : "")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(line.kind == .folder(canOpen: true) || line.kind == .more ? .isButton : [])
    }

    /// The largest ones first. After so many, the rest is one line until it is clicked.
    static let limit = 10

    static func lines(_ backup: BackupModel, _ sizes: [Int64: Int64]?, _ open: Open) -> [Line] {
        var lines: [Line] = []
        let repo = backup.repo, sources = backup.config.sources, unticked = backup.config.excludedPaths
        func join(_ folder: String, _ name: String) -> String { (folder as NSString).appendingPathComponent(name) }
        func isIn(_ path: String, _ folder: String) -> Bool { path.hasPrefix(folder == "/" ? "/" : folder + "/") }
        func bytes(_ path: String) -> Int64? { repo.present(at: path).map { $0.isFolder ? sizes?[$0.node] ?? 0 : $0.size } }
        // What was unticked is still in the backup until the next one.
        let taken = Dictionary(unticked.map { ($0, bytes($0) ?? 0) }, uniquingKeysWith: { a, _ in a })
        func size(_ path: String, _ node: Int64) -> Int64? {
            // One that is in another one is part of its size.
            let inside = taken.filter { t in isIn(t.key, path) && !taken.keys.contains { isIn(t.key, $0) } }
            return sizes.map { ($0[node] ?? 0) - inside.values.reduce(0, +) }
        }
        func isBefore(_ a: Line, _ b: Line) -> Bool {
            (a.size ?? -1) != (b.size ?? -1) ? (a.size ?? -1) > (b.size ?? -1) : a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
        func add(_ line: Line, _ node: Int64) {
            let path = line.id, depth = line.depth + 1
            let items = (try? repo.children(of: node, at: .everything))?.filter { !$0.isDeleted && taken[join(path, $0.name)] == nil } ?? []
            let left = taken.keys.filter { ($0 as NSString).deletingLastPathComponent == path }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            var line = line
            line.kind = .folder(canOpen: !items.isEmpty || !left.isEmpty)
            lines.append(line)
            guard open.folders.contains(path) else { return }
            /// Not for one line more, which would take the room of that line.
            func shown(_ count: Int) -> Int { open.complete.contains(path) || count <= limit + 1 ? count : limit }

            let folders = items.filter(\.isFolder).map { f in
                (line: Line(id: join(path, f.name), title: f.name, depth: depth, kind: .folder(canOpen: false), size: size(join(path, f.name), f.node)), node: f.node)
            }.sorted { isBefore($0.line, $1.line) }
            for f in folders.prefix(shown(folders.count)) { add(f.line, f.node) }
            let rest = folders.dropFirst(shown(folders.count)), files = items.filter { !$0.isFolder }
            if !rest.isEmpty {
                lines.append(Line(id: path + "/\0folders", title: "\(rest.count.formatted()) smaller folders…", depth: depth, kind: .more, size: sizes.map { _ in rest.reduce(0) { $0 + ($1.line.size ?? 0) } }))
            }
            if !files.isEmpty { lines.append(Line(id: path + "/\0files", title: Format.count(files.count, "file"), depth: depth, kind: .files, size: files.reduce(0) { $0 + $1.size })) }
            for l in left.prefix(shown(left.count)) { lines.append(Line(id: l, title: (l as NSString).lastPathComponent, depth: depth, kind: .left)) }
            if left.count > shown(left.count) { lines.append(Line(id: path + "/\0left", title: "\((left.count - limit).formatted()) more that aren't included…", depth: depth, kind: .more)) }
        }
        let top = sources.map { path in
            let found = repo.present(at: path)
            return (line: Line(id: path, title: OverviewTab.short(path), depth: 0, kind: found == nil ? .new : .folder(canOpen: false), size: found.flatMap { $0.isFolder ? size(path, $0.node) : $0.size }), found: found)
        }
        for t in top.sorted(by: { isBefore($0.line, $1.line) }) {
            if let found = t.found, found.isFolder { add(t.line, found.node) } else { lines.append(t.line) }
        }
        return lines
    }
}

extension WhatList.Line.Kind {
    var isFolder: Bool { if case .folder = self { true } else { false } }
}
