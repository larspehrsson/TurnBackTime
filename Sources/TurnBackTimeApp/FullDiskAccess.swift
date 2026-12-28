import AppKit

/// The permission to read everything of this user. Without it, macOS keeps every program out of much of
/// ~/Library, and nothing asks the user about that.
enum FullDiskAccess {
    /// Only a program with the permission can open these. Not every Mac has the second one.
    private static let files = ["/Library/Application Support/com.apple.TCC/TCC.db", NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db"]

    /// Asked once: macOS gives it to an app when that is opened again.
    static let isOn = files.contains { path in
        let file = open(path, O_RDONLY | O_CLOEXEC)
        if file >= 0 { close(file) }
        return file >= 0
    }

    static func openSettings() {
        URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles").map { _ = NSWorkspace.shared.open($0) }
    }
}
