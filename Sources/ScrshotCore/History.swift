import Darwin
import Foundation

/// Persists rename history to `history.jsonl` and restores original filenames on undo.
public enum History {
    /// A single line stored in ``Paths/history``.
    public struct Record: Codable, Sendable {
        public var from: String
        public var to: String
        public var at: Date
    }

    /// Appends a rename record to ``Paths/history`` under an exclusive file lock.
    public static func append(from: URL, to: URL) {
        let record = Record(from: from.path, to: to.path, at: Date())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let line = try? encoder.encode(record) else { return }
        var data = line
        data.append(0x0A)
        do {
            try FileManager.default.createDirectory(at: Paths.supportDirectory, withIntermediateDirectories: true)
            let url = Paths.history
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            flock(handle.fileDescriptor, LOCK_EX)
            defer { flock(handle.fileDescriptor, LOCK_UN) }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            Log.debug("could not record rename: \(error.localizedDescription)")
        }
    }

    /// Restores the most recent rename in ``Paths/history`` whose renamed file still exists.
    ///
    /// Leaves the `com.screenslate.named` extended attribute intact so the watcher
    /// does not immediately rename the restored file again.
    public static func undoLast() throws -> URL {
        var records = load()
        guard let index = records.lastIndex(where: { FileManager.default.fileExists(atPath: $0.to) }) else {
            throw ScrshotError.message("Nothing to undo")
        }
        let record = records[index]
        let source = URL(fileURLWithPath: record.to)
        let destination = URL(fileURLWithPath: record.from)
        if FileManager.default.fileExists(atPath: destination.path) {
            throw ScrshotError.message(
                "Can't restore \(destination.lastPathComponent) because that name is already in the folder"
            )
        }
        try FileManager.default.moveItem(at: source, to: destination)
        records.remove(at: index)
        try save(records)
        return destination
    }

    /// Restores `file` to the original filename saved in its `com.screenslate.original-name` attribute.
    ///
    /// Also removes any matching entries from ``Paths/history``. Leaves `com.screenslate.named`
    /// intact so the watcher does not re-rename the file.
    public static func undo(file: URL) throws -> URL {
        let file = file.standardizedFileURL
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw ScrshotError.message("No file at \(file.path)")
        }
        guard let original = Marker.originalName(file) else {
            throw ScrshotError.message("\(file.lastPathComponent) has no saved original name")
        }
        let destination = file.deletingLastPathComponent().appending(path: original)
        if FileManager.default.fileExists(atPath: destination.path) {
            throw ScrshotError.message(
                "Can't restore \(original) because that name is already in the folder"
            )
        }
        try FileManager.default.moveItem(at: file, to: destination)
        var records = load()
        records.removeAll { URL(fileURLWithPath: $0.to).standardizedFileURL.path == file.path }
        try? save(records)
        return destination
    }

    private static func load() -> [Record] {
        guard let data = try? Data(contentsOf: Paths.history),
              let text = String(data: data, encoding: .utf8)
        else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            try? decoder.decode(Record.self, from: Data(line.utf8))
        }
    }

    private static func save(_ records: [Record]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var data = Data()
        for record in records {
            var line = try encoder.encode(record)
            line.append(0x0A)
            data.append(line)
        }
        try FileManager.default.createDirectory(at: Paths.supportDirectory, withIntermediateDirectories: true)
        try data.write(to: Paths.history, options: .atomic)
    }
}
