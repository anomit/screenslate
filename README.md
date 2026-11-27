# screenslate

Renames macOS screenshot file names based on the actual contents within. Uses Apple Vision and, if available, Apple Intelligence.

No more digging through a folder full of `Screenshot 2026-11-26 at 8.15.20 PM.png` files to find the one you took yesterday.

```text
Screenshot 2026-11-26 at 8.15.20 PM.png
→ 2026-11-26 20.15.20 GitHub PR 142 login redirect.png
```

- **Sortable filenames:** Prefixes each file with its capture time (`yyyy-MM-dd HH.mm.ss`, using dots because colons aren't allowed in Finder) and appends ` 2`, ` 3`, etc. if two shots land in the same second.
- **On-device naming:** Reads text with Apple Vision and turns it into a short title with Apple Intelligence when enabled. If Apple Intelligence is off, it picks the best heading from the screen text instead.
- **Safe by default:** Leaves screen recordings (`.mov`) and existing screenshots alone, and supports `undo`.

## Requirements

- macOS 26 on Apple silicon
- Swift command-line tools (`xcode-select --install`)
- Optional: Apple Intelligence enabled in **System Settings → Apple Intelligence & Siri** for summarized titles

## Quick start

```sh
make install
```

This builds a release binary, installs it to `~/.local/bin/screenslate`, and starts a `launchd` login agent (`local.screenslate`) that watches your screenshot folder.

### Which folder gets watched?

- If macOS already saves screenshots to a custom folder outside `Desktop`, `Documents`, and `Downloads`, `screenslate` watches it as-is without changing your settings.
- If macOS saves screenshots to `Desktop`, `Documents`, or `Downloads`, `install` creates `~/Screenshots` and points macOS screenshots there. Those three folders are privacy-protected, so a background `launchd` agent often cannot read them reliably.
- To pick a specific folder yourself, run `screenslate install --folder ~/path/to/folder`.

### Running the command

If `~/.local/bin` is not in your `PATH`, add it to your shell config or run `~/.local/bin/screenslate` directly:

```sh
~/.local/bin/screenslate status
```

To stop the background watcher:

```sh
make uninstall
# or
~/.local/bin/screenslate uninstall
```

Uninstalling stops and removes the `launchd` agent and restores your previous macOS screenshot folder if `install` changed it. The binary at `~/.local/bin/screenslate` stays in place for manual use.

## Commands

| Command | What it does |
| --- | --- |
| `screenslate rename <file>...` | Rename one or more image files now |
| `screenslate rename --all [folder]` | Rename all unnamed system screenshots already in the folder |
| `screenslate watch [folder]` | Watch a folder in the foreground and rename new screenshots |
| `screenslate install` | Install the binary and start the background login agent |
| `screenslate uninstall` | Stop the background agent and restore the screenshot folder if changed |
| `screenslate status` | Show Apple Intelligence status, screenshot folder, and agent state |
| `screenslate undo [file]` | Restore the latest rename, or restore a specific file to its original name |

### Options

| Flag | Description |
| --- | --- |
| `--dry-run` | Print the target path without moving the file |
| `--verbose`, `-v` | Print the OCR text recognized from the image |
| `--quiet`, `-q` | Suppress notifications and status output |
| `--folder PATH`, `-f PATH` | Override the screenshot folder for `install`, `watch`, or `rename --all` |

### Examples

```sh
# Preview what a screenshot would be named without modifying it
screenslate rename --dry-run --verbose "Screenshot 2026-11-26 at 8.15.20 PM.png"

# Rename a backlog of existing screenshots in your screenshot folder
screenslate rename --all

# Undo the most recent rename
screenslate undo
```

## How titles are chosen

1. **OCR:** Vision (`RecognizeTextRequest`) extracts text from the image in reading order.
2. **Apple Intelligence (if available):** An on-device `FoundationModels` session generates a 3–8 word title from the window title, document name, or main subject.
3. **Heading fallback:** If Apple Intelligence is off, unavailable, or times out after 60 seconds, `screenslate` picks the best-scoring line (preferring Vision headings, lines near the top of the image, and 2–8 word phrases).
4. **No-text fallback:** If no text is found, Vision (`ClassifyImageRequest`) supplies a subject label (filtering out generic labels like `screen` or `monitor`), falling back to `Untitled capture`.
5. **Sanitization:** Strips path-unsafe characters (`/`, `:`, `\`), drops trailing image extensions, and caps the title at 8 words and 70 characters.

Run `screenslate status` to see which naming path is active. Watcher logs go to `~/Library/Logs/screenslate.log`.

## Undo and rename tracking

Every rename writes two extended attributes on the file (`com.screenslate.named` and `com.screenslate.original-name`) and appends a record to `~/Library/Application Support/screenslate/history.jsonl`.

- `screenslate undo` restores the most recent renamed file from `history.jsonl`.
- `screenslate undo <file>` restores that specific file using its `com.screenslate.original-name` attribute.
- Because `com.screenslate.named` stays on the file, the background watcher will not re-rename a file you undid.

## Development

```sh
make build     # swift build -c release
make test      # run filename rule checks (no images or Apple Intelligence needed)
swift run screenslate rename --dry-run path/to/Screenshot.png
```

### Project layout

| Path | Responsibility |
| --- | --- |
| `Sources/ScrshotCore/` | Core library: filename rules, OCR + model naming, folder watcher, undo history, `launchd` service |
| `Sources/screenslate/` | Thin CLI entry point |
| `Sources/checks/` | Standalone checks for filename sanitization, collision handling, and filtering |
| `docs/extensibility.md` | Architecture, extension points, invariants, and guide for building a menu bar app on `ScrshotCore` |
