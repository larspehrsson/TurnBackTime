import SwiftUI
import TurnBackTimeCore

/// A program that shows the differences between two files.
struct CompareTool: Identifiable, Equatable {
    /// The identifier of an app, or the path of a program that the user chose.
    var id: String
    var name: String
    /// What to start with the two files. Nil to open them both with the app.
    var program: String?
    var arguments: [String] = []
    var app: URL?

    /// Those we know how to start, and what to start in each. The first one that is there is used unless the user chooses.
    private static let known: [(ids: [String], name: String, program: String, arguments: [String])] = [
        (["app.kaleidoscope.v4", "app.kaleidoscope.v3", "com.blackpixel.kaleidoscope"], "Kaleidoscope", "MacOS/ksdiff", ["--no-stdin", "--diff"]),
        (["com.ScooterSoftware.BeyondCompare"], "Beyond Compare", "MacOS/bcomp", []),
        (["com.araxis.merge"], "Araxis Merge", "Utilities/compare", []),
        (["com.sourcegear.DiffMerge"], "DiffMerge", "MacOS/DiffMerge", ["--nosplash"]),
        (["com.perforce.p4merge"], "P4Merge", "MacOS/p4merge", []),
        (["org.gnome.meld", "org.gnome.Meld"], "Meld", "MacOS/Meld", []),
        (["com.barebones.bbedit"], "BBEdit", "Helpers/bbdiff", []),
        (["com.apple.FileMerge"], "FileMerge", "MacOS/FileMerge", ["-left", "", "-right", ""]),
        (["com.microsoft.VSCode"], "Visual Studio Code", "Resources/app/bin/code", ["--diff"]),
        (["com.jetbrains.intellij"], "IntelliJ IDEA", "MacOS/idea", ["diff"]),
    ]

    static func installed(find: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }) -> [CompareTool] {
        known.compactMap { k in
            for id in k.ids {
                guard let app = find(id) else { continue }
                let program = app.path + "/Contents/" + k.program
                return CompareTool(id: k.ids[0], name: k.name, program: FileManager.default.isExecutableFile(atPath: program) ? program : nil, arguments: k.arguments, app: app)
            }
            return nil
        }
    }

    /// Another app, or a program or script that takes two files.
    static func at(_ path: String) -> CompareTool? {
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else { return nil }
        let url = URL(fileURLWithPath: path), name = url.deletingPathExtension().lastPathComponent
        guard let bundle = Bundle(url: url), path.hasSuffix(".app") else {
            return FileManager.default.isExecutableFile(atPath: path) ? CompareTool(id: path, name: url.lastPathComponent, program: path) : nil
        }
        if let one = installed(find: { $0 == bundle.bundleIdentifier ? url : nil }).first { return one }
        return CompareTool(id: path, name: name, app: url)
    }

    static let setting = "compareWith"

    /// What the user chose, or else the first one that is there.
    static func current(_ chosen: String = UserDefaults.standard.string(forKey: setting) ?? "", among installed: [CompareTool] = installed()) -> CompareTool? {
        installed.first { $0.id == chosen } ?? at(chosen) ?? installed.first
    }

    func command(_ old: String, _ new: String) -> [String] {
        guard arguments.contains("") else { return arguments + [old, new] }
        var files = [new, old]
        return arguments.map { $0.isEmpty ? files.removeLast() : $0 }
    }

    /// The version from the backup is on the left. `failed` says why the program didn't start.
    func compare(_ old: String, with new: String, failed: @escaping (String) -> Void) {
        func report(_ why: String) { DispatchQueue.main.async { failed(why) } }
        guard let program else {
            guard let app else { return report("\(name) isn't there any more.") }
            NSWorkspace.shared.open([old, new].map { URL(fileURLWithPath: $0) }, withApplicationAt: app, configuration: .init()) { _, error in
                if let error { report(error.localizedDescription) }
            }
            return
        }
        let process = Process(), started = Date()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = command(old, new)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // Many end with 1 when the files differ, and some only when their window is closed.
        process.terminationHandler = { p in
            if p.terminationStatus > 1, Date().timeIntervalSince(started) < 5 { report("\(name) stopped with error \(p.terminationStatus).") }
        }
        do { try process.run() } catch { report(error.localizedDescription) }
    }
}

struct CompareSettings: View {
    @AppStorage(CompareTool.setting) private var chosen = ""
    @State private var installed: [CompareTool] = []
    @State private var problem: String?

    var body: some View {
        Section {
            Picker("Compare files with", selection: Binding(get: { current?.id ?? "" }, set: { $0 == Self.other ? choose() : (chosen = $0) })) {
                ForEach(tools) { Text($0.name).tag($0.id) }
                if tools.isEmpty { Text("None").tag("") }
                Divider()
                Text("Other…").tag(Self.other)
            }
            if let problem { Text(problem).foregroundStyle(.red) }
            Text("In Recovery, right-click a file to compare a version of it with the file that is on this Mac now.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } header: { Text("Comparing") }
        .onAppear { installed = CompareTool.installed() }
    }

    private static let other = "other"
    private var current: CompareTool? { CompareTool.current(chosen, among: installed) }
    private var tools: [CompareTool] { installed + (current.map { installed.contains($0) ? [] : [$0] } ?? []) }

    private func choose() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.message = "Choose an app, or a program or script that takes two files"
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let path = panel.url?.path else { return }
        guard let tool = CompareTool.at(path) else { problem = "\((path as NSString).lastPathComponent) isn't a program."; return }
        (chosen, problem) = (tool.id, nil)
    }
}

struct SettingsWindow: View {
    var body: some View {
        Form {
            CompareSettings()
            UpdateSettings()
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}
