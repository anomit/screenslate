import Darwin
import Foundation

/// Watches a screenshot folder and renames new screenshots in place.
///
/// Only image files matching ``Filename/shouldRename(_:)`` and lacking the screenslate
/// extended attribute are processed; screen recordings and pre-existing files are skipped.
public enum Watch {
    private static let keepAlive = WatchBox()

    /// Starts monitoring `folder` and blocks the process using `dispatchMain()`.
    ///
    /// - Important: Must be called on the main thread. Calling `dispatchMain()` from a
    ///   Swift concurrency cooperative thread traps with `SIGTRAP`.
    public static func run(folder: URL) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            throw ScrshotError.message("No screenshot folder at \(folder.path)")
        }

        let engine = try WatchEngine(folder: folder)
        keepAlive.engine = engine
        try engine.start()
        Log.info("Watching \(folder.path)")
        Log.info("New screenshots are renamed in place. Screen recordings are left alone.")
        Log.info(Intelligence.summary())
        // dispatchMain() must run on the real main thread (see ScreenslateMain.main).
        dispatchMain()
    }
}

private final class WatchBox: @unchecked Sendable {
    var engine: WatchEngine?
}

/// Owns the directory file descriptor and debounces filesystem write events into ``Inbox``.
private final class WatchEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.screenslate.watch")
    private let inbox: Inbox
    private var pending: DispatchWorkItem?
    private var source: DispatchSourceFileSystemObject?
    private let fd: Int32

    init(folder: URL) throws {
        inbox = Inbox(folder: folder)
        let opened = open(folder.path, O_EVTONLY)
        guard opened >= 0 else {
            throw ScrshotError.message("Can't watch \(folder.path): \(String(cString: strerror(errno)))")
        }
        fd = opened
    }

    func start() throws {
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: .write,
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.schedule()
        }
        source.setCancelHandler { [fd] in
            close(fd)
        }
        self.source = source
        source.resume()
        Task.detached {
            Renamer.prewarm()
        }
        schedule()
    }

    private func schedule() {
        pending?.cancel()
        let inbox = self.inbox
        let work = DispatchWorkItem {
            Task { await inbox.kick() }
        }
        pending = work
        queue.asyncAfter(deadline: .now() + 0.4, execute: work)
    }
}

/// Serializes directory scans so overlapping write events coalesce without double-renaming files.
private actor Inbox {
    private let folder: URL
    private var finished: Set<String> = []
    private var attempts: [String: Int] = [:]
    private var busy = false
    private var again = false
    private var primed = false

    init(folder: URL) {
        self.folder = folder
    }

    func kick() async {
        if busy {
            again = true
            return
        }
        busy = true
        defer { busy = false }
        repeat {
            again = false
            await pass()
        } while again
    }

    private func pass() async {
        prime()
        for url in pendingScreenshots(in: folder) {
            let key = url.path
            if finished.contains(key) { continue }
            let tries = attempts[key, default: 0]
            if tries >= 2 {
                finished.insert(key)
                Log.error("left \(url.lastPathComponent) unchanged after it failed twice")
                continue
            }
            attempts[key] = tries + 1

            let stable = await waitUntilStable(url)
            guard stable, FileManager.default.fileExists(atPath: url.path) else { continue }
            guard Filename.shouldRename(url), !Marker.contains(url) else {
                finished.insert(key)
                continue
            }

            do {
                let result = try await Renamer.rename(url: url, dryRun: false, notify: true)
                finished.insert(key)
                finished.insert(result.destination.path)
            } catch {
                Log.error("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    /// Marks screenshots older than 20 seconds at startup as already seen so existing files stay untouched.
    private func prime() {
        guard !primed else { return }
        primed = true
        let cutoff = Date().addingTimeInterval(-20)
        for url in pendingScreenshots(in: folder) where captureDate(url) < cutoff {
            finished.insert(url.path)
        }
    }

    /// Polls `url`'s file size until two consecutive non-zero reads match, waiting for macOS to finish writing.
    private func waitUntilStable(_ url: URL) async -> Bool {
        var last: Int?
        var hits = 0
        for _ in 0..<25 {
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size > 0, size == last {
                hits += 1
                if hits >= 2 { return true }
            } else {
                hits = 0
            }
            last = size
            try? await Task.sleep(for: .milliseconds(150))
        }
        return (last ?? 0) > 0
    }
}

/// Lists unnamed, unmarked system screenshot images in `folder`, ordered oldest first.
func pendingScreenshots(in folder: URL) -> [URL] {
    guard let urls = try? FileManager.default.contentsOfDirectory(
        at: folder,
        includingPropertiesForKeys: [.isRegularFileKey, .creationDateKey],
        options: [.skipsHiddenFiles]
    ) else {
        return []
    }
    return urls.filter { url in
        let regular = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
        return regular && Filename.shouldRename(url) && !Marker.contains(url)
    }.sorted { captureDate($0) < captureDate($1) }
}
