import SwiftUI
import TurnBackTimeCore

/// A tree of folders with a checkbox for each.
struct FolderPicker: View {
    @Binding var selection: FolderSelection
    /// Only about what is shown, as in Finder. Hidden folders in a ticked folder are backed up.
    @AppStorage("showHiddenFolders") private var showHidden = false
    @State private var shortcut: Any?
    @Binding var followLinks: Bool
    /// To show the size of each folder without what this leaves out.
    @StateObject private var sizes: FolderSizes
    @StateObject private var root = FolderNode(path: NSHomeDirectory())

    init(selection: Binding<FolderSelection>, followLinks: Binding<Bool>, config: BackupConfig = BackupConfig(name: "", destination: "", sources: [])) {
        (_selection, _followLinks) = (selection, followLinks)
        _sizes = StateObject(wrappedValue: FolderSizes.current(for: config))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            List {
                FolderRow(node: root, selection: $selection, showHidden: showHidden, sizes: sizes, expanded: true)
                ForEach(others, id: \.self) { FolderRow(node: FolderNode(path: $0), selection: $selection, showHidden: showHidden, sizes: sizes) }
            }
            .listStyle(.bordered)
            HStack {
                Toggle("Show hidden folders (⇧⌘.)", isOn: $showHidden)
                if !showHidden && hiddenTicks > 0 { Text("\(Format.count(hiddenTicks, "choice")) in hidden folders").font(.caption).foregroundStyle(.secondary) }
            }
            .help("Folders whose name starts with a dot. In a ticked folder they are backed up whether they are shown or not.")
            Toggle("Follow symbolic links", isOn: $followLinks)
                .help("Also backs up what links point to, in its own place. The links themselves are always backed up. What you leave out stays out.")
            HStack {
                Text("New folders inside a ticked folder are included automatically.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Add Other Folder…") {
                    if let path = BackupModel.chooseFolder(message: "Choose a folder to back up", prompt: "Add"), selection.state(of: path) != .on {
                        selection.toggle(path, contents: FolderNode.contents)
                    }
                }
            }
        }
        .onAppear {
            // Not a keyboardShortcut: with Shift, the key gives another character on many keyboards.
            shortcut = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard Self.isShowHidden(event) else { return event }
                if !event.isARepeat { showHidden.toggle() }
                return nil
            }
        }
        .onDisappear {
            shortcut.map(NSEvent.removeMonitor)
            shortcut = nil
            sizes.stop()
        }
    }

    /// Shift-Command-Period, as in Finder.
    static func isShowHidden(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift] && event.characters(byApplyingModifiers: []) == "."
    }

    /// Ticked or unticked folders that can't be seen now.
    private var hiddenTicks: Int { selection.included.union(selection.excluded).filter { $0.contains("/.") }.count }

    /// Sources that aren't in the home folder.
    private var others: [String] { selection.included.filter { $0 != root.path && !$0.hasPrefix(root.path + "/") }.sorted() }
}

final class FolderNode: ObservableObject, Identifiable {
    let path: String
    var id: String { path }
    lazy var children: [FolderNode] = Self.contents(path).filter {
        let v = try? URL(fileURLWithPath: $0).resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return v?.isDirectory == true && v?.isSymbolicLink != true
    }.map(FolderNode.init)

    init(path: String) { self.path = path }

    static func contents(_ folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .sorted { a, b in
                // Hidden ones last: there are many, and they are rarely what someone looks for.
                a.hasPrefix(".") == b.hasPrefix(".") ? a.localizedStandardCompare(b) == .orderedAscending : b.hasPrefix(".")
            }.map { (folder as NSString).appendingPathComponent($0) }
    }
}

private struct FolderRow: View {
    @ObservedObject var node: FolderNode
    @Binding var selection: FolderSelection
    var showHidden: Bool
    @ObservedObject var sizes: FolderSizes
    @State var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded { ForEach(children) { FolderRow(node: $0, selection: $selection, showHidden: showHidden, sizes: sizes) } }
        } label: {
            HStack(spacing: 6) {
                MixedCheckbox(state: selection.state(of: node.path), label: name) { selection.toggle(node.path, contents: FolderNode.contents) }.fixedSize()
                Image(nsImage: NSWorkspace.shared.icon(forFile: node.path)).resizable().frame(width: 16, height: 16)
                Text(name).foregroundStyle(name.hasPrefix(".") ? .secondary : .primary).lineLimit(1)
                Spacer(minLength: 0)
                size
            }
        }
        .onAppear { sizes.look(at: node.path, isOpen: expanded) }
        .onChange(of: expanded) { if expanded { sizes.look(at: node.path, isOpen: true) } }
    }

    @ViewBuilder private var size: some View {
        let size = sizes.size(of: node.path)
        Group {
            if let size, size.isExcluded {
                Text("Excluded").help("See the exclusions")
            } else if let size, size.isComplete {
                Text(Format.size(size.bytes)).help("Without what the exclusions leave out")
            } else if let size {
                Text(size.bytes > 0 ? "> " + Format.size(size.bytes) : "–").help("Without folders that macOS protects. Open them to see how large they are.")
            } else {
                Text("…").foregroundStyle(.tertiary).accessibilityLabel("Measuring")
            }
        }
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .fixedSize()
    }

    private var children: [FolderNode] { showHidden ? node.children : node.children.filter { !($0.path as NSString).lastPathComponent.hasPrefix(".") } }
    private var name: String { (node.path as NSString).lastPathComponent }
}

/// SwiftUI has no checkbox that can be half ticked.
private struct MixedCheckbox: NSViewRepresentable {
    var state: FolderSelection.State
    var label: String
    var action: () -> Void

    func makeNSView(context: Context) -> NSButton {
        let b = NSButton(checkboxWithTitle: "", target: context.coordinator, action: #selector(Coordinator.clicked))
        b.allowsMixedState = true
        return b
    }

    func updateNSView(_ b: NSButton, context: Context) {
        context.coordinator.action = action
        b.state = state == .on ? .on : state == .off ? .off : .mixed
        b.setAccessibilityLabel(label)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject {
        var action: () -> Void = {}
        @objc func clicked() { action() }
    }
}
