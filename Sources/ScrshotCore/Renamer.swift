import Foundation
import FoundationModels
import Vision

/// Outcome of a single screenshot rename operation.
public struct RenameResult: Sendable {
    /// Original standardized path before renaming.
    public var source: URL
    /// Target path computed for the screenshot.
    public var destination: URL
    /// Sanitized title embedded in ``destination``.
    public var title: String
    /// `true` if the file was moved on disk; `false` on dry runs or no-op renames.
    public var moved: Bool
}

/// A single Vision OCR line with its normalized coordinates (bottom-left origin).
struct TextLine: Sendable {
    var text: String
    var confidence: Float
    var midY: CGFloat
    var minX: CGFloat
    var isTitle: Bool
}

/// Reports whether the on-device Apple Intelligence model can generate screenshot titles.
public enum Intelligence {
    /// `true` when ``SystemLanguageModel/default`` is ready to accept requests.
    public static var isAvailable: Bool {
        SystemLanguageModel.default.isAvailable
    }

    /// Human-readable description of the active title-generation path.
    public static func summary() -> String {
        switch SystemLanguageModel.default.availability {
        case .available:
            return "Apple Intelligence is available, so names come from the text in the image."
        case .unavailable(let reason):
            switch reason {
            case .appleIntelligenceNotEnabled:
                return "Apple Intelligence is off. Names come from the text on screen until you turn it on in System Settings → Apple Intelligence & Siri."
            case .deviceNotEligible:
                return "This Mac can't run Apple Intelligence. Names come from the text on screen."
            case .modelNotReady:
                return "Apple Intelligence is still downloading. Names come from the text on screen until it finishes."
            @unknown default:
                return "Apple Intelligence is unavailable. Names come from the text on screen."
            }
        }
    }
}

/// Extracts text from screenshots and renames them in place.
public enum Renamer {
    /// System prompt used when generating titles with ``LanguageModelSession``.
    static let instructions = """
        You name screenshot files for Finder. You receive text recognized in \
        the image. Answer with a specific title the owner can recognize later. \
        Prefer the window title, document name, or the main subject. Use three \
        to eight words. Do not say screenshot. Do not include a date, a time, \
        or a file extension.
        """

    /// Generates a title for an image at `url` and renames it in place.
    ///
    /// Unlike ``Watch``, this accepts any supported image file without checking
    /// ``Filename/shouldRename(_:)``. When `dryRun` is `false` and the name changes,
    /// this moves the file, writes extended attributes for undo, appends to ``History``,
    /// and optionally posts a macOS notification.
    public static func rename(url: URL, dryRun: Bool, notify: Bool) async throws -> RenameResult {
        let source = url.standardizedFileURL
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw ScrshotError.message("No file at \(source.path)")
        }
        guard Filename.isImageFile(source) else {
            throw ScrshotError.message("\(source.lastPathComponent) is not an image")
        }

        let title = try await chooseTitle(for: source)
        let destination = Filename.destination(
            for: source,
            title: title,
            takenAt: captureDate(source)
        )
        if dryRun || destination.standardizedFileURL.path == source.path {
            return RenameResult(source: source, destination: destination, title: title, moved: false)
        }

        try FileManager.default.moveItem(at: source, to: destination)
        Marker.apply(destination, originalName: source.lastPathComponent)
        History.append(from: source, to: destination)
        Log.info("\(source.lastPathComponent) -> \(destination.lastPathComponent)")
        if notify {
            postNotification(title: "Screenslate", body: title)
        }
        return RenameResult(source: source, destination: destination, title: title, moved: true)
    }

    /// Loads the on-device language model ahead of the first screenshot when available.
    public static func prewarm() {
        guard Intelligence.isAvailable else { return }
        let session = LanguageModelSession(instructions: instructions)
        session.prewarm()
    }

    /// Renames every unnamed, unmarked system screenshot in `folder`.
    ///
    /// Returns `0` if every eligible screenshot succeeded, or `1` if any file failed.
    public static func renameAll(in folder: URL, dryRun: Bool) async -> Int32 {
        let shots = pendingScreenshots(in: folder)
        if shots.isEmpty {
            Log.info("No system screenshots in \(folder.path)")
            return 0
        }
        Log.info("Renaming \(shots.count) screenshot\(shots.count == 1 ? "" : "s") in \(folder.path)")
        var failed: Int32 = 0
        for url in shots {
            do {
                let result = try await rename(url: url, dryRun: dryRun, notify: false)
                print(result.destination.path)
                if dryRun {
                    Log.info("dry run, left the file in place")
                }
            } catch {
                Log.error("\(url.lastPathComponent): \(error.localizedDescription)")
                failed = 1
            }
        }
        return failed
    }

    /// Chooses a sanitized title via OCR → Apple Intelligence → heading heuristic → image classification.
    private static func chooseTitle(for url: URL) async throws -> String {
        let lines = try await recognize(url)
        if Log.verbose {
            for line in readingOrder(lines) {
                Log.debug(line.text)
            }
        }
        if lines.isEmpty {
            if let label = await classificationLabel(for: url) {
                Log.debug("classification: \(label)")
                return Filename.sanitizeTitle(label)
            }
            return Filename.untitled
        }
        if Intelligence.isAvailable {
            do {
                let generated = try await titleFromModel(lines)
                let clean = Filename.sanitizeTitle(generated)
                if clean != Filename.untitled {
                    return clean
                }
            } catch {
                Log.info("Apple Intelligence did not name this one (\(error.localizedDescription)). Using the text on screen.")
            }
        }
        return Filename.sanitizeTitle(heuristicTitle(lines))
    }

    /// Caps on-device model generation at 60 seconds so a stalled call falls back to OCR headings.
    private static func titleFromModel(_ lines: [TextLine]) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await generate(lines)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(60))
                throw ScrshotError.message("timed out")
            }
            defer { group.cancelAll() }
            guard let title = try await group.next() else {
                throw ScrshotError.message("no title")
            }
            return title
        }
    }

    /// Runs a fresh `LanguageModelSession` per screenshot so prior prompts don't fill the context window.
    private static func generate(_ lines: [TextLine]) async throws -> String {
        let session = LanguageModelSession(
            model: SystemLanguageModel.default,
            instructions: instructions
        )
        let response = try await session.respond(to: prompt(for: lines), schema: try titleSchema())
        return try response.content.value(String.self, forProperty: "title")
    }

    /// Builds the structured-output schema manually because `FoundationModelsMacros`
    /// ships with Xcode and is not included in the standalone Command Line Tools.
    private static func titleSchema() throws -> GenerationSchema {
        try GenerationSchema(
            root: DynamicGenerationSchema(
                name: "ScreenshotTitle",
                description: "A short Finder title for one screenshot.",
                properties: [
                    DynamicGenerationSchema.Property(
                        name: "title",
                        description: "Three to eight words naming the specific subject. No date, no file extension, no quotes.",
                        schema: DynamicGenerationSchema(type: String.self)
                    )
                ]
            ),
            dependencies: []
        )
    }

    private static func prompt(for lines: [TextLine]) -> String {
        let ordered = readingOrder(lines)
        var body = ordered.map(\.text).joined(separator: "\n")
        if body.count > 3500 {
            body = String(body.prefix(3500))
        }
        let headings = ordered.filter(\.isTitle).map(\.text)
        if headings.isEmpty {
            return "Text recognized in the screenshot:\n\n\(body)"
        }
        return "Headings:\n\(headings.joined(separator: "\n"))\n\nText recognized in the screenshot:\n\n\(body)"
    }

    private static func recognize(_ url: URL) async throws -> [TextLine] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        let observations = try await request.perform(on: url)
        return observations.compactMap { observation in
            let candidate = observation.topCandidates(1).first
            let raw = candidate?.string ?? observation.transcript
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let confidence = candidate?.confidence ?? observation.confidence
            guard confidence >= 0.25 else { return nil }
            let minX = min(observation.topLeft.x, observation.bottomLeft.x)
            let midY = (observation.topLeft.y + observation.bottomLeft.y) / 2
            return TextLine(
                text: text,
                confidence: confidence,
                midY: midY,
                minX: minX,
                isTitle: observation.isTitle
            )
        }
    }

    /// Falls back to Vision image classification for textless images, skipping generic display labels.
    private static func classificationLabel(for url: URL) async -> String? {
        let generic: Set<String> = [
            "screen", "monitor", "display", "television", "computer", "laptop",
            "electronics", "device", "artifact", "equipment", "font", "text"
        ]
        do {
            let observations = try await ClassifyImageRequest().perform(on: url)
            for observation in observations.prefix(5) where observation.confidence >= 0.15 {
                let primary = observation.identifier.split(separator: ",").first.map(String.init) ?? observation.identifier
                let label = primary.replacingOccurrences(of: "_", with: " ")
                if !generic.contains(label.lowercased()) {
                    return label
                }
            }
        } catch {
            Log.debug("image classification failed: \(error.localizedDescription)")
        }
        return nil
    }

    /// Orders lines top-to-bottom (descending `midY` in Vision's bottom-left coordinates), then left-to-right.
    private static func readingOrder(_ lines: [TextLine]) -> [TextLine] {
        lines.sorted { lhs, rhs in
            if abs(lhs.midY - rhs.midY) > 0.012 {
                return lhs.midY > rhs.midY
            }
            return lhs.minX < rhs.minX
        }
    }

    private static func heuristicTitle(_ lines: [TextLine]) -> String {
        let best = lines.max { score($0) < score($1) }
        return best?.text ?? Filename.untitled
    }

    /// Scores an OCR line as a title candidate, favoring Vision headings, top-of-screen text, and 2–8 word lines.
    private static func score(_ line: TextLine) -> Float {
        let words = line.text.split(separator: " ").count
        var value = line.confidence
        if line.isTitle { value += 4 }
        if line.midY > 0.82 { value += 2 }
        if words >= 2 && words <= 8 { value += 2 }
        if words > 14 { value -= 3 }
        if line.text.count < 3 { value -= 2 }
        return value
    }
}
