import Darwin
import Foundation

/// Persists which folder `install` configured so `uninstall` can restore prior macOS settings.
struct InstallRecord: Codable {
    var managedFolder: String
    var changedScreenshotLocation: Bool
    var previousLocation: String?
    var previousLocationWasUnset: Bool
}

/// Manages installation, removal, and status reporting for the `local.screenslate` LaunchAgent.
public enum HelperService {
    /// `launchd` job label for the background watcher.
    public static let label = "local.screenslate"

    /// Installs the release binary to ``Paths/binary``, configures the watched folder, and loads the LaunchAgent.
    ///
    /// When `requested` is `nil`, reuses macOS's current screenshot folder if it is outside
    /// Desktop, Documents, and Downloads; otherwise switches new screenshots to `~/Screenshots`.
    public static func install(folder requested: URL?) throws -> String {
        let existing = ScreenshotLocation.current()
        let choice = chooseFolder(requested: requested, existing: existing)
        try FileManager.default.createDirectory(at: choice.folder, withIntermediateDirectories: true)

        let binary = try binaryToInstall()
        let uid = getuid()
        _ = Shell.capture("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
        if FileManager.default.fileExists(atPath: Paths.launchAgentPlist.path) {
            _ = Shell.capture("/bin/launchctl", ["bootout", "gui/\(uid)", Paths.launchAgentPlist.path])
        }

        try installBinary(binary)
        if choice.changed {
            ScreenshotLocation.set(choice.folder)
        }
        try writePlist(folder: choice.folder)
        try writeRecord(InstallRecord(
            managedFolder: choice.folder.path,
            changedScreenshotLocation: choice.changed,
            previousLocation: choice.previous,
            previousLocationWasUnset: choice.previousWasUnset
        ))

        _ = Shell.capture("/bin/launchctl", ["enable", "gui/\(uid)/\(label)"])
        let (code, output) = Shell.capture(
            "/bin/launchctl",
            ["bootstrap", "gui/\(uid)", Paths.launchAgentPlist.path]
        )
        guard code == 0 else {
            throw ScrshotError.message(output.isEmpty ? "Could not start the background helper" : output)
        }

        var lines = [
            "Watching \(choice.folder.path)",
            "New screenshots are renamed in place. Screen recordings are left alone.",
        ]
        if choice.changed {
            lines.append("macOS will now save screenshots to \(choice.folder.path).")
        }
        lines.append(Intelligence.summary())
        lines.append("Log: \(Paths.logFile.path)")
        lines.append("Undo the latest rename with: screenslate undo")
        return lines.joined(separator: "\n")
    }

    /// Stops and removes the LaunchAgent and restores the previous macOS screenshot folder if `install` changed it.
    public static func uninstall() throws -> String {
        let uid = getuid()
        _ = Shell.capture("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
        if FileManager.default.fileExists(atPath: Paths.launchAgentPlist.path) {
            _ = Shell.capture("/bin/launchctl", ["bootout", "gui/\(uid)", Paths.launchAgentPlist.path])
            try? FileManager.default.removeItem(at: Paths.launchAgentPlist)
        }

        var note = "Stopped the background helper."
        if let record = loadRecord(), record.changedScreenshotLocation {
            if record.previousLocationWasUnset {
                ScreenshotLocation.set(nil)
                note += " Screenshots save to the Desktop again."
            } else if let previous = record.previousLocation {
                ScreenshotLocation.set(URL(fileURLWithPath: previous))
                note += " Screenshots save to \(previous) again."
            }
        } else {
            note += " Screenshots still save to \(ScreenshotLocation.resolvedDefault().path)."
        }
        note += " The screenslate command is still at \(Paths.binary.path)."
        return note
    }

    /// Returns a multi-line status summary covering Apple Intelligence, screenshot folder, agent state, and log path.
    public static func status() -> String {
        var lines: [String] = [Intelligence.summary()]
        if ScreenshotLocation.current() == nil {
            lines.append("Screenshots save to \(ScreenshotLocation.desktop.path) (the Desktop default).")
        } else {
            lines.append("Screenshots save to \(ScreenshotLocation.resolvedDefault().path).")
        }
        if FileManager.default.fileExists(atPath: Paths.launchAgentPlist.path) {
            let (code, _) = Shell.capture("/bin/launchctl", ["print", "gui/\(getuid())/\(label)"])
            lines.append(code == 0 ? "Background helper is loaded." : "Background helper is installed but not loaded.")
            if let record = loadRecord() {
                lines.append("Helper watches \(record.managedFolder).")
            }
        } else {
            lines.append("Background helper is not installed. Run: screenslate install")
        }
        lines.append("Log: \(Paths.logFile.path)")
        return lines.joined(separator: "\n")
    }

    private struct FolderChoice {
        var folder: URL
        var changed: Bool
        var previous: String?
        var previousWasUnset: Bool
    }

    /// Prefers macOS's existing screenshot folder when it lies outside Desktop, Documents, and Downloads.
    ///
    /// A background `launchd` agent typically cannot read those TCC-protected folders without
    /// a permission prompt that never appears.
    private static func chooseFolder(requested: URL?, existing: URL?) -> FolderChoice {
        if let requested {
            let folder = requested.standardizedFileURL
            if let existing {
                return FolderChoice(
                    folder: folder,
                    changed: existing.standardizedFileURL.path != folder.path,
                    previous: existing.path,
                    previousWasUnset: false
                )
            }
            let desktop = ScreenshotLocation.desktop.standardizedFileURL.path
            return FolderChoice(
                folder: folder,
                changed: folder.path != desktop,
                previous: nil,
                previousWasUnset: true
            )
        }
        if let existing, !Paths.isProtected(existing) {
            return FolderChoice(folder: existing, changed: false, previous: nil, previousWasUnset: false)
        }
        return FolderChoice(
            folder: ScreenshotLocation.preferredFolder,
            changed: true,
            previous: existing?.path,
            previousWasUnset: existing == nil
        )
    }

    /// Returns the binary to copy into `~/.local/bin`, building a release binary first when run from `.build/debug/`.
    private static func binaryToInstall() throws -> URL {
        guard let current = Bundle.main.executableURL else {
            throw ScrshotError.message("Can't find this executable")
        }
        guard current.path.contains("/.build/debug/"), let root = packageRoot(containing: current) else {
            return current
        }
        try? FileHandle.standardError.write(contentsOf: Data("Building a release binary…\n".utf8))
        let code = Shell.inherit("/usr/bin/swift", ["build", "-c", "release"], directory: root)
        guard code == 0 else {
            throw ScrshotError.message("Release build failed")
        }
        let release = root.appending(path: ".build/release/screenslate")
        guard FileManager.default.isExecutableFile(atPath: release.path) else {
            throw ScrshotError.message("Built binary not found at \(release.path)")
        }
        return release
    }

    private static func packageRoot(containing executable: URL) -> URL? {
        var dir = executable.deletingLastPathComponent()
        for _ in 0..<6 {
            if FileManager.default.fileExists(atPath: dir.appending(path: "Package.swift").path) {
                return dir
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { return nil }
            dir = parent
        }
        return nil
    }

    private static func installBinary(_ source: URL) throws {
        let destination = Paths.binary
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if source.standardizedFileURL.path != destination.standardizedFileURL.path {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: source, to: destination)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
        _ = Shell.capture("/usr/bin/xattr", ["-d", "com.apple.quarantine", destination.path])
        let (code, output) = Shell.capture("/usr/bin/codesign", ["--sign", "-", "--force", destination.path])
        if code != 0 {
            Log.error("codesign failed: \(output)")
        }
    }

    private static func writePlist(folder: URL) throws {
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [Paths.binary.path, "watch", folder.path],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 2,
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Background",
            "StandardOutPath": Paths.logFile.path,
            "StandardErrorPath": Paths.logFile.path,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try FileManager.default.createDirectory(
            at: Paths.launchAgentPlist.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: Paths.launchAgentPlist, options: .atomic)
    }

    private static func writeRecord(_ record: InstallRecord) throws {
        try FileManager.default.createDirectory(at: Paths.supportDirectory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(record)
        try data.write(to: Paths.installRecord, options: .atomic)
    }

    private static func loadRecord() -> InstallRecord? {
        guard let data = try? Data(contentsOf: Paths.installRecord) else { return nil }
        return try? JSONDecoder().decode(InstallRecord.self, from: data)
    }
}
