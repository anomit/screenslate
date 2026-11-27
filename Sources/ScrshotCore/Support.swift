import Darwin
import Foundation

/// Writes status, verbose OCR output, and errors to `stderr`.
public enum Log {
    /// When `true`, ``debug(_:)`` prints recognized OCR lines and diagnostic details.
    nonisolated(unsafe) public static var verbose = false
    /// When `true`, ``info(_:)`` messages and notifications are suppressed.
    nonisolated(unsafe) public static var quiet = false

    public static func info(_ message: String) {
        guard !quiet else { return }
        write(message)
    }

    public static func debug(_ message: String) {
        guard verbose else { return }
        write(message)
    }

    public static func error(_ message: String) {
        write("screenslate: \(message)")
    }

    private static func write(_ message: String) {
        var line = message
        if !line.hasSuffix("\n") {
            line.append("\n")
        }
        try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
    }
}

/// User-facing error reported by screenslate commands.
public enum ScrshotError: LocalizedError {
    case message(String)

    public var errorDescription: String? {
        switch self {
        case .message(let text):
            return text
        }
    }
}

/// Filesystem locations used by screenslate and its LaunchAgent.
public enum Paths {
    public static var home: URL {
        FileManager.default.homeDirectoryForCurrentUser
    }

    /// Installed executable run by the background LaunchAgent.
    public static var binary: URL {
        home.appending(path: ".local/bin/screenslate")
    }

    /// LaunchAgent plist for `local.screenslate`.
    public static var launchAgentPlist: URL {
        home.appending(path: "Library/LaunchAgents/local.screenslate.plist")
    }

    /// Combined `stdout`/`stderr` log for the background watcher.
    public static var logFile: URL {
        home.appending(path: "Library/Logs/screenslate.log")
    }

    /// Directory holding `install.json` and `history.jsonl`.
    public static var supportDirectory: URL {
        home.appending(path: "Library/Application Support/screenslate")
    }

    public static var installRecord: URL {
        supportDirectory.appending(path: "install.json")
    }

    public static var history: URL {
        supportDirectory.appending(path: "history.jsonl")
    }

    /// Returns `true` if `url` sits inside Desktop, Documents, or Downloads.
    ///
    /// Those directories are TCC-protected and generally unreadable from a headless `launchd` agent.
    public static func isProtected(_ url: URL) -> Bool {
        let root = home.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return ["Desktop", "Documents", "Downloads"].contains { name in
            let folder = root + "/" + name
            return path == folder || path.hasPrefix(folder + "/")
        }
    }
}

/// Reads and updates macOS's `com.apple.screencapture` save directory.
public enum ScreenshotLocation {
    private static let domainName = "com.apple.screencapture"

    /// Returns the configured screenshot folder, or `nil` when macOS is using its Desktop default.
    public static func current() -> URL? {
        guard let raw = CFPreferencesCopyAppValue("location" as CFString, domainName as CFString) as? String,
              !raw.isEmpty
        else {
            return nil
        }
        let expanded = (raw as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }

    public static var desktop: URL {
        Paths.home.appending(path: "Desktop")
    }

    /// Default non-protected folder used by ``HelperService/install(folder:)`` when macOS points at Desktop/Documents/Downloads.
    public static var preferredFolder: URL {
        Paths.home.appending(path: "Screenshots")
    }

    /// Returns ``current()``, or ``desktop`` when no custom folder is configured.
    public static func resolvedDefault() -> URL {
        current() ?? desktop
    }

    /// Sets `com.apple.screencapture`'s `location` preference, or clears it back to the Desktop default when `nil`.
    public static func set(_ url: URL?) {
        let domain = domainName as CFString
        if let url {
            CFPreferencesSetAppValue("location" as CFString, url.path as CFString, domain)
        } else {
            CFPreferencesSetAppValue("location" as CFString, nil, domain)
        }
        CFPreferencesAppSynchronize(domain)
    }
}

/// Returns `url`'s creation date, falling back to the current time if unavailable.
func captureDate(_ url: URL) -> Date {
    (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
}

/// Expands a leading tilde (`~`) and returns a standardized file URL.
public func expandPath(_ text: String) -> URL {
    let expanded = (text as NSString).expandingTildeInPath
    return URL(fileURLWithPath: expanded).standardizedFileURL
}

/// Reads and writes extended attributes on renamed files for deduplication and undo.
enum Marker {
    private static let named = "com.screenslate.named"
    private static let original = "com.screenslate.original-name"

    /// Returns `true` if `url` already carries the `com.screenslate.named` marker.
    static func contains(_ url: URL) -> Bool {
        size(url, named) >= 0
    }

    /// Marks `url` as processed and records its original filename for ``History/undo(file:)``.
    static func apply(_ url: URL, originalName: String) {
        write(url, named, Data("1".utf8))
        write(url, original, Data(originalName.utf8))
    }

    /// Returns the original filename stored on `url`, if present.
    static func originalName(_ url: URL) -> String? {
        guard let data = read(url, original),
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty
        else {
            return nil
        }
        return text
    }

    private static func size(_ url: URL, _ name: String) -> Int {
        url.path.withCString { path in
            name.withCString { attr in
                Int(getxattr(path, attr, nil, 0, 0, 0))
            }
        }
    }

    private static func read(_ url: URL, _ name: String) -> Data? {
        let length = size(url, name)
        guard length > 0 else { return nil }
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { buffer in
            url.path.withCString { path in
                name.withCString { attr in
                    getxattr(path, attr, buffer.baseAddress, length, 0, 0)
                }
            }
        }
        guard copied >= 0 else { return nil }
        return data.prefix(copied)
    }

    private static func write(_ url: URL, _ name: String, _ data: Data) {
        _ = data.withUnsafeBytes { buffer in
            url.path.withCString { path in
                name.withCString { attr in
                    setxattr(path, attr, buffer.baseAddress, buffer.count, 0, 0)
                }
            }
        }
    }
}

/// Minimal `Process` helper for running system tools (`launchctl`, `codesign`, `xattr`, `swift`).
enum Shell {
    @discardableResult
    static func inherit(_ path: String, _ arguments: [String], directory: URL? = nil) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            Log.error(error.localizedDescription)
            return 1
        }
    }

    static func capture(_ path: String, _ arguments: [String]) -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            let text = String(data: data, encoding: .utf8) ?? ""
            return (process.terminationStatus, text.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return (1, error.localizedDescription)
        }
    }
}

/// Posts a macOS banner notification via `osascript` unless ``Log/quiet`` is enabled.
func postNotification(title: String, body: String) {
    guard !Log.quiet else { return }
    let script = """
    display notification "\(appleScriptString(body))" with title "\(appleScriptString(title))"
    """
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", script]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try? process.run()
}

private func appleScriptString(_ text: String) -> String {
    text
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
}
