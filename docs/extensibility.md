# Extending screenslate

`screenslate` is split into a reusable library (`ScrshotCore`) and a thin CLI (`Sources/screenslate/main.swift`). There is no runtime plugin loader. To extend behavior, edit one of the seams in `ScrshotCore` or build a new front end (such as a menu bar app) on top of it.

Whenever you change filename formatting or filtering, add coverage in `Sources/checks/main.swift` and run `make test`. Those checks run without screenshots or Apple Intelligence.

## Architecture and data flow

```text
New file lands in watched folder
  │
  ▼
Watch (Watcher.swift)
  ├─ Ignores files older than 20s at startup (protects existing backlog)
  ├─ Waits until file size stabilizes across consecutive reads
  └─ Gates on Filename.shouldRename(url) && !Marker.contains(url)
  │
  ▼
Renamer.rename (Renamer.swift)
  ├─ chooseTitle(for:)
  │    1. Vision OCR (RecognizeTextRequest)
  │    2. Apple Intelligence structured output (if available, 60s timeout)
  │    3. Heuristic heading score (fallback)
  │    4. Vision image classification (if no text) → "Untitled capture"
  ├─ Filename.destination(for:title:takenAt:)
  └─ Side effects: move file → write xattrs → append history.jsonl → optional notification
```

`Watch` and `HelperService` stay free of naming logic. All naming policy lives in `Filename.swift` and `Renamer.swift`.

## Public library API (`ScrshotCore`)

| Symbol | Purpose |
| --- | --- |
| `Renamer.rename(url:dryRun:notify:)` | Renames one image file and returns `RenameResult`. Accepts any supported image without requiring a system screenshot filename. |
| `Renamer.renameAll(in:dryRun:)` | Renames all pending system screenshots in a folder (same filter as the watcher). |
| `Renamer.prewarm()` | Prewarms the on-device `LanguageModelSession` before the first screenshot arrives. |
| `Watch.run(folder:)` | Starts watching a folder and blocks the process via `dispatchMain()`. Must be called on the main thread. |
| `Filename` | Title sanitization (`sanitizeTitle`), timestamped stems (`stem`), collision-free paths (`destination`), and watcher eligibility (`shouldRename`). |
| `History` | Appends rename records (`append`), undoes the latest rename (`undoLast`), or undoes a specific file (`undo(file:)`). |
| `HelperService` | Installs, uninstalls, and reports status for the `local.screenslate` `launchd` agent. |
| `ScreenshotLocation` | Reads or updates `com.apple.screencapture`'s `location` preference. |
| `Intelligence` | Reports `isAvailable` and a human-readable `summary()` of Apple Intelligence state. |

## Extension points and invariants

### 1. Title generation (`Sources/ScrshotCore/Renamer.swift`)

All naming strategies converge in `Renamer.chooseTitle(for:)`.

- **Adjusting the model prompt:** Edit `Renamer.instructions` and `Renamer.prompt(for:)`. Keep the prompt asking for a short subject title without dates, times, or file extensions; `Filename.sanitizeTitle` cleans the output afterward, but a tight prompt gives much better titles.
- **Structured output schema:** `titleSchema()` builds a `DynamicGenerationSchema` manually rather than using `@Generable` macros, because `FoundationModelsMacros` ships with Xcode and is absent from the standalone Command Line Tools. Keep this manual schema if you want `swift build` to work without full Xcode.
- **Session lifecycle:** `generate(_:)` creates a fresh `LanguageModelSession` per screenshot so prior screenshots do not accumulate in the transcript and overflow the context window. Keep one session per shot.
- **Tuning the non-AI fallback:** `score(_:)` ranks OCR lines when Apple Intelligence is off, unavailable, or times out (60s cap in `titleFromModel`). It rewards `isTitle`, lines near the top of the image (`midY > 0.82`; Vision's coordinate origin is the bottom-left), and 2–8 word lines, while penalizing paragraphs (>14 words) and tiny fragments (<3 characters).
- **Tuning no-text images:** `classificationLabel(for:)` uses `ClassifyImageRequest` and skips generic terms (`screen`, `monitor`, `display`, etc.). Expand that `generic` set whenever classification yields unhelpful labels.
- **Adding another namer (e.g., an external model or app-specific rules):** Branch inside `chooseTitle(for:)`, return a plain title string (no timestamp, no extension), and pass it through `Filename.sanitizeTitle`.

### 2. Filename format and collisions (`Sources/ScrshotCore/Filename.swift`)

- **`sanitizeTitle(_:)`** strips trailing image extensions, keeps letters, numbers, and `#&'+.-`, collapses everything else to spaces, and caps the output at 8 words and 70 characters. Empty strings or bare `"screenshot"` / `"screen shot"` become `Filename.untitled` (`"Untitled capture"`).
- **`stem(title:takenAt:timeZone:)`** formats the capture time as `yyyy-MM-dd HH.mm.ss` (dots instead of colons for Finder compatibility) and truncates to stay under 240 UTF-8 bytes.
- **`destination(...)`** appends the original extension and resolves collisions with ` 2`, ` 3`, … up to ` 100`. If the computed destination equals the source path, the file is left in place.
- **Invariant:** `looksNamedByUs(_:)` matches the `yyyy-MM-dd HH.mm.ss ` prefix so the watcher will not re-rename already-named files. If you change the timestamp format in `stem`, update the regex in `looksNamedByUs` in the same change and update `Sources/checks/main.swift`.

### 3. File filtering and watcher behavior (`Filename.swift` & `Watcher.swift`)

The watcher and `rename --all` only process files that pass `Filename.shouldRename(_:)` and do not carry the `com.screenslate.named` extended attribute:

- Must be a regular, non-hidden file with an image extension (`png`, `jpg`, `jpeg`, `tif`, `tiff`, `heic`, `heif`). This is what leaves `.mov` screen recordings untouched.
- Must start with `Screenshot` or `Screen Shot` (`isSystemScreenshotName`). For non-English macOS locales, add the localized prefix here.
- Must not match `looksNamedByUs`.

Watcher safeguards in `Sources/ScrshotCore/Watcher.swift`:

- `Inbox.prime()` marks any screenshot older than 20 seconds at startup as already finished, so starting the agent does not rename your existing archive.
- `waitUntilStable(_:)` polls file size until two consecutive reads match and are non-zero, avoiding reads while macOS is still flushing the PNG.
- Each file is retried at most twice (`attempts >= 2`) before being skipped.

### 4. Post-rename actions and undo (`Renamer.swift`, `History.swift`, `Support.swift`)

`Renamer.rename` is the single place that mutates files on disk. After computing `destination`, it:

1. Moves the file within the same directory.
2. Sets extended attributes `com.screenslate.named` (`"1"`) and `com.screenslate.original-name` (`<old filename>`).
3. Appends a JSON line (`from`, `to`, `at`) to `history.jsonl` under an exclusive `flock`.
4. Calls `postNotification(title: "Screenslate", body: title)` when `notify == true` (enabled in `watch`, disabled in `rename` and `rename --all`).

How undo works:

- `History.undoLast()` scans `history.jsonl` from the end for the most recent `to` path that still exists and moves it back to `from`.
- `History.undo(file:)` reads the `com.screenslate.original-name` extended attribute directly from the file, moves it back, and prunes matching entries from `history.jsonl`.
- Neither path clears `com.screenslate.named`, so the watcher does not immediately rename a file you just undid.

If you add another post-rename side effect (such as Finder tags, Spotlight comments, or moving files into subfolders), also update `History.undoLast` and `History.undo(file:)` if it should be reversible.

### 5. Adding a CLI subcommand (`Sources/screenslate/main.swift`)

Option parsing and command dispatch live in `Sources/screenslate/main.swift`.

- **Main-thread rule:** `ScreenslateMain.main()` is intentionally synchronous rather than `async`. `watch` runs directly on the real main thread because `Watch.run` calls `dispatchMain()`, which traps (`SIGTRAP`) if invoked from Swift concurrency's cooperative thread pool. All other commands spawn a `Task` that calls `exit(...)`. Keep this split when adding commands.
- Prefer delegating to `ScrshotCore` (`Renamer`, `History`, `ScreenshotLocation`, `HelperService`) rather than putting filesystem or Vision logic in the CLI target.

### 6. Building a menu bar app on `ScrshotCore`

`ScrshotCore` is already structured to be linked from an AppKit or SwiftUI menu bar target alongside the CLI:

- **Do not call `Watch.run(folder:)` from an AppKit app.** `Watch.run` calls `dispatchMain()`, which conflicts with `NSApplicationMain` / `@main App`. Instead, expose `WatchEngine` (or add a non-blocking `Watch.start(folder:) -> WatchHandle` wrapper in `Watcher.swift`) so the app owns the watcher's lifetime on its existing run loop and can pause/resume it.
- **Notifications:** Pass `notify: false` to `Renamer.rename` (or make notifications configurable in `WatchEngine`) if the menu bar app displays recent renames in its own UI or uses `UNUserNotificationCenter`.
- **Menu items:** Wire status text to `Intelligence.summary()` and `ScreenshotLocation.resolvedDefault()`, and wire an Undo menu item to `History.undoLast()`.
- **Folder permissions:** A GUI app launched by the user can prompt for Desktop/Documents/Downloads access once, unlike a headless `launchd` agent. Even so, keeping `HelperService.chooseFolder`'s preference for a dedicated folder avoids TCC friction.

## Installed file layout

| Path | Contents |
| --- | --- |
| `~/.local/bin/screenslate` | Ad-hoc signed release binary run by the `launchd` agent |
| `~/Library/LaunchAgents/local.screenslate.plist` | Login agent (`Label: local.screenslate`, runs `screenslate watch <folder>`) |
| `~/Library/Logs/screenslate.log` | Combined stdout/stderr from the background watcher |
| `~/Library/Application Support/screenslate/install.json` | Watched folder and previous macOS screenshot location (used by `uninstall`) |
| `~/Library/Application Support/screenslate/history.jsonl` | Append-only JSON Lines log of renames (used by `undo`) |

When `screenslate install` is invoked from `.build/debug/screenslate`, it automatically runs `swift build -c release` and installs the release binary. After editing source code, re-run `make install` to update the running background agent.
