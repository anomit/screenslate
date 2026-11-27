import Foundation
import ScrshotCore

@main
struct Checks {
    static func main() {
        var failures = 0
        func expect(_ condition: Bool, _ message: String) {
            if !condition {
                failures += 1
                fputs("FAIL \(message)\n", stderr)
            }
        }

        let zone = TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let sampleDate = calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 26, hour: 14, minute: 45, second: 3
        ))!

        expect(Filename.sanitizeTitle("Fix/login: redirect") == "Fix login redirect", "separators")
        expect(Filename.sanitizeTitle("PR #142 AT&T") == "PR #142 AT&T", "marks")
        expect(
            Filename.sanitizeTitle("one two three four five six seven eight nine ten")
                == "one two three four five six seven eight",
            "word cap"
        )
        expect(Filename.sanitizeTitle("   ") == Filename.untitled, "blank")
        expect(Filename.sanitizeTitle("screenshot") == Filename.untitled, "generic")
        expect(Filename.sanitizeTitle("report.png") == "report", "extension")

        let stripped = Filename.sanitizeTitle("a/b:c\\d\n e")
        expect(
            !stripped.contains("/") && !stripped.contains(":") && !stripped.contains("\\") && !stripped.contains("\n"),
            "illegal"
        )
        expect(stripped == "a b c d e", "illegal words")

        expect(
            Filename.stem(title: "Fix/login: redirect", takenAt: sampleDate, timeZone: zone)
                == "2026-11-26 14.45.03 Fix login redirect",
            "stem"
        )

        let source = URL(fileURLWithPath: "/shots/Screenshot.png")
        var taken: Set<String> = []
        let first = Filename.destination(for: source, title: "Fix login", takenAt: sampleDate, timeZone: zone) {
            taken.contains($0.path)
        }
        expect(first.lastPathComponent == "2026-11-26 14.45.03 Fix login.png", "first name")
        taken.insert(first.path)
        let second = Filename.destination(for: source, title: "Fix login", takenAt: sampleDate, timeZone: zone) {
            taken.contains($0.path)
        }
        expect(second.lastPathComponent == "2026-11-26 14.45.03 Fix login 2.png", "collision")

        let named = URL(fileURLWithPath: "/shots/2026-11-26 14.45.03 Fix login.png")
        let same = Filename.destination(for: named, title: "Fix login", takenAt: sampleDate, timeZone: zone) {
            $0.path == named.path
        }
        expect(same.path == named.path, "already named")

        expect(Filename.isSystemScreenshotName("Screenshot 2026-11-26 at 8.15.20\u{202F}PM.png"), "narrow space")
        expect(Filename.isSystemScreenshotName("Screen Shot 2024-01-02 at 1.02.03 PM.png"), "screen shot")
        expect(!Filename.isSystemScreenshotName("Screen Recording 2026-11-26 at 1.00.00 PM.mov"), "recording")
        expect(Filename.looksNamedByUs("2026-11-26 14.45.03 Fix login 2.png"), "ours")
        expect(!Filename.looksNamedByUs("Screenshot 2026-11-26 at 8.15.20 PM.png"), "not ours")
        expect(Filename.shouldRename(URL(fileURLWithPath: "/s/Screenshot 1.png")), "should rename")
        expect(!Filename.shouldRename(URL(fileURLWithPath: "/s/notes.png")), "notes")
        expect(!Filename.shouldRename(URL(fileURLWithPath: "/s/Screen Recording 1.mov")), "movie")

        if failures == 0 {
            print("ok")
            return
        }
        fputs("\(failures) failed\n", stderr)
        exit(1)
    }
}
