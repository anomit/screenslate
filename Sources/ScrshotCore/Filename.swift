import Foundation

/// Builds Finder-safe filenames for screenshots and identifies unnamed macOS screenshots.
public enum Filename {
    /// Fallback title used when no readable text or useful subject label is available.
    public static let untitled = "Untitled capture"

    /// Normalizes a raw title into a short, Finder-safe phrase.
    ///
    /// Strips trailing image extensions, replaces path-unsafe characters (`/`, `:`, `\`)
    /// with spaces, and caps the result at 8 words and 70 characters. Returns ``untitled``
    /// for blank input or generic words like `"screenshot"`.
    public static func sanitizeTitle(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let loweredFull = text.lowercased()
        for ext in ["png", "jpg", "jpeg", "tif", "tiff", "heic", "heif"] {
            let suffix = "." + ext
            if loweredFull.hasSuffix(suffix) {
                text.removeLast(suffix.count)
                break
            }
        }

        var tokens: [String] = []
        var token = ""
        func flush() {
            let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
            if trimmed.contains(where: { $0.isLetter || $0.isNumber }) {
                tokens.append(trimmed)
            }
            token = ""
        }

        for character in text {
            if character.isLetter || character.isNumber || "#&'+.-".contains(character) {
                token.append(character)
            } else {
                flush()
            }
        }
        flush()

        if tokens.count > 8 {
            tokens = Array(tokens.prefix(8))
        }
        var title = tokens.joined(separator: " ")
        if title.count > 70 {
            let sliced = String(title.prefix(70))
            if let space = sliced.lastIndex(of: " ") {
                title = String(sliced[..<space])
            } else {
                title = sliced
            }
        }
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: " .-"))
        let folded = title.lowercased()
        if title.count < 2 || folded == "screenshot" || folded == "screen shot" {
            return untitled
        }
        return title
    }

    /// Formats `<yyyy-MM-dd HH.mm.ss> <sanitized title>` without a file extension.
    ///
    /// Uses dots in the timestamp because colons are illegal in Finder filenames,
    /// and truncates the stem to stay within 240 UTF-8 bytes.
    public static func stem(title: String, takenAt: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let stamp = formatter.string(from: takenAt)
        var stem = "\(stamp) \(sanitizeTitle(title))"
        while stem.lengthOfBytes(using: .utf8) > 240, !stem.isEmpty {
            stem.removeLast()
        }
        return stem.trimmingCharacters(in: .whitespaces)
    }

    /// Computes a collision-free destination URL in `source`'s directory.
    ///
    /// Appends ` 2`, ` 3`, and so on when a target path already exists. If the candidate
    /// matches `source` itself, that path is returned unchanged.
    public static func destination(
        for source: URL,
        title: String,
        takenAt: Date,
        timeZone: TimeZone = .current,
        exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> URL {
        let folder = source.deletingLastPathComponent()
        let ext = source.pathExtension.isEmpty ? "png" : source.pathExtension
        let base = stem(title: title, takenAt: takenAt, timeZone: timeZone)

        func candidate(_ suffix: String) -> URL {
            folder.appending(path: base + suffix + "." + ext)
        }

        let first = candidate("")
        if !exists(first) || sameFile(first, source) {
            return first
        }
        var n = 2
        while n < 100 {
            let next = candidate(" \(n)")
            if !exists(next) || sameFile(next, source) {
                return next
            }
            n += 1
        }
        return candidate(" \(n)")
    }

    /// Returns `true` if `url` has a supported still-image file extension.
    public static func isImageFile(_ url: URL) -> Bool {
        ["png", "jpg", "jpeg", "tif", "tiff", "heic", "heif"].contains(url.pathExtension.lowercased())
    }

    /// Returns `true` for default English macOS screenshot prefixes (`Screenshot` or `Screen Shot`).
    ///
    /// Screen recordings use `Screen Recording` and intentionally do not match.
    public static func isSystemScreenshotName(_ filename: String) -> Bool {
        filename.hasPrefix("Screenshot") || filename.hasPrefix("Screen Shot")
    }

    /// Returns `true` if `filename` already begins with a screenslate timestamp (`yyyy-MM-dd HH.mm.ss `).
    ///
    /// Keep this pattern in sync with ``stem(title:takenAt:timeZone:)`` so the watcher
    /// does not re-process files it just renamed.
    public static func looksNamedByUs(_ filename: String) -> Bool {
        filename.wholeMatch(of: /^\d{4}-\d{2}-\d{2} \d{2}\.\d{2}\.\d{2} .+/) != nil
    }

    /// Returns `true` when `url` is a non-hidden image that still carries a system screenshot name.
    public static func shouldRename(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard !name.hasPrefix(".") else { return false }
        guard isImageFile(url) else { return false }
        guard !looksNamedByUs(name) else { return false }
        return isSystemScreenshotName(name)
    }

    private static func sameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL.path == rhs.standardizedFileURL.path
    }
}
