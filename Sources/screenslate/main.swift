import Foundation
import ScrshotCore

private let usage = """
screenslate names a macOS screenshot from the words on screen.

A shot of a pull request comes out like:
  2026-11-26 20.15.20 GitHub PR 142 login redirect.png

Commands
  screenslate rename <file>...       Rename these images now
  screenslate rename --all [folder]  Rename system screenshots already in a folder
  screenslate watch [folder]         Rename new screenshots as they land
  screenslate install                Rename new screenshots in the background
  screenslate uninstall              Stop the background helper
  screenslate status                 Show where screenshots go, and whether the helper is running
  screenslate undo [file]            Restore the latest rename, or one file

Options
  --dry-run     Print the new name and leave the file alone
  --quiet       Skip the notification and extra messages
  --verbose     Print the text read from the image
  --folder PATH Use this folder instead of the current screenshot folder

install watches the folder macOS already saves screenshots into when that
folder is outside Desktop, Documents, and Downloads. Otherwise it creates
~/Screenshots and points new screenshots there. Screen recordings are not
renamed. Existing screenshots stay as they are until you run rename --all.
"""

/// CLI entry point for `screenslate`.
///
/// Kept synchronous so `watch` can call `dispatchMain()` on the real main thread;
/// all other commands run inside a `Task` and terminate via `exit(_:)`.
@main
struct ScreenslateMain {
    static func main() {
        let options = Options.parse()
        Log.quiet = options.quiet
        Log.verbose = options.verbose
        if options.command == "watch" {
            do {
                try Watch.run(folder: targetFolder(options))
            } catch {
                Log.error(error.localizedDescription)
                exit(1)
            }
            return
        }
        Task {
            exit(await run(options))
        }
        dispatchMain()
    }

    private static func run(_ options: Options) async -> Int32 {
        do {
            switch options.command {
            case "help":
                print(usage)
                return 0
            case nil:
                print(usage)
                return 0
            case "rename":
                if options.all {
                    return await Renamer.renameAll(in: targetFolder(options), dryRun: options.dryRun)
                }
                if options.positionals.isEmpty {
                    throw ScrshotError.message("Pass image files, or --all to rename screenshots already in a folder.")
                }
                var failed: Int32 = 0
                for path in options.positionals {
                    do {
                        let result = try await Renamer.rename(
                            url: expandPath(path),
                            dryRun: options.dryRun,
                            notify: false
                        )
                        print(result.destination.path)
                        if options.dryRun {
                            Log.info("dry run, left the file in place")
                        }
                    } catch {
                        Log.error(error.localizedDescription)
                        failed = 1
                    }
                }
                return failed
            case "install":
                print(try HelperService.install(folder: explicitFolder(options)))
                return 0
            case "uninstall":
                print(try HelperService.uninstall())
                return 0
            case "status":
                print(HelperService.status())
                return 0
            case "undo":
                let restored: URL
                if let path = options.positionals.first {
                    restored = try History.undo(file: expandPath(path))
                } else {
                    restored = try History.undoLast()
                }
                print(restored.path)
                return 0
            default:
                throw ScrshotError.message("Unknown command \(options.command ?? ""). Run screenslate for help.")
            }
        } catch {
            Log.error(error.localizedDescription)
            return 1
        }
    }
}

/// Parsed command-line flags, subcommand, and positional arguments.
private struct Options {
    var quiet = false
    var verbose = false
    var dryRun = false
    var all = false
    var folder: String?
    var command: String?
    var positionals: [String] = []

    static func parse() -> Options {
        var options = Options()
        let args = Array(CommandLine.arguments.dropFirst())
        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--quiet", "-q":
                options.quiet = true
            case "--verbose", "-v":
                options.verbose = true
            case "--dry-run":
                options.dryRun = true
            case "--all":
                options.all = true
            case "--help", "-h":
                options.command = "help"
            case "--folder", "-f":
                index += 1
                if index < args.count {
                    options.folder = args[index]
                } else {
                    options.command = "help"
                }
            default:
                if arg.hasPrefix("-") {
                    fputs("screenslate: unknown option \(arg)\n", stderr)
                    options.command = "help"
                } else if options.command == nil {
                    options.command = arg
                } else {
                    options.positionals.append(arg)
                }
            }
            index += 1
        }
        return options
    }
}

private func explicitFolder(_ options: Options) -> URL? {
    if let folder = options.folder {
        return expandPath(folder)
    }
    if let positional = options.positionals.first, options.command != "rename" || options.all {
        return expandPath(positional)
    }
    return nil
}

private func targetFolder(_ options: Options) -> URL {
    explicitFolder(options) ?? ScreenshotLocation.resolvedDefault()
}
