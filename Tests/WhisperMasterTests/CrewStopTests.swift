import XCTest

@testable import WhisperMaster

/// `CrewStop`: what the STOP file says, and the rule that only a line this app wrote counts as its own.
final class CrewStopTests: XCTestCase {
    private let kitLine = "stopped 2026-12-04T13:08:02.262Z account-pin\n"
    private let appLine = "stopped 2026-12-04T13:08:02.262Z app"
    private let kolkata = TimeZone(identifier: "Asia/Kolkata")!
    private let british = Locale(identifier: "en_GB")

    func testTheRealKitLineGivesItsWordAndItsTimeAndIsNotTheApps() {
        let stop = CrewStop.read(text: kitLine, appLine: nil)
        XCTAssertEqual(stop, CrewStop(at: crewDate("2026-12-04T13:08:02.262Z"), word: "account-pin", byApp: false))
        XCTAssertFalse(CrewStop.read(text: kitLine, appLine: appLine).byApp, "another line was saved")
    }

    func testTheLineTheAppSavedIsTheApps() {
        XCTAssertTrue(CrewStop.read(text: appLine + "\n", appLine: appLine).byApp)
        XCTAssertTrue(CrewStop.read(text: "  " + appLine + " \n\n", appLine: appLine).byApp, "trimmed on both sides")
        XCTAssertEqual(CrewStop.appLine(at: crewDate("2026-12-04T13:08:02.000Z")), "stopped 2026-12-04T13:08:02.000Z app")
    }

    /// `crew stop --global --reason app` is not person-gated and writes the word `app` with its own time.
    func testTheWordAppWithAnotherTimeIsNotTheApps() {
        let stop = CrewStop.read(text: "stopped 2026-12-04T13:09:00.000Z app\n", appLine: appLine)
        XCTAssertEqual(stop.word, "app")
        XCTAssertFalse(stop.byApp)
        XCTAssertFalse(CrewStop.read(text: "stopped 2026-12-04T13:09:00.000Z app\n", appLine: nil).byApp)
    }

    func testAnythingThatIsNotTheKitLineFailsClosed() {
        let odd: [String?] = [
            nil, "", "   \n", "stopped\n", "stopped app\n", "garbage", "stopped 2026-12-04 app",
            "stopped 2026-12-04T13:08:02.262Zjunk app",
            appLine + " and more words",  // a multi-word reason is not the line that the app saved
            "app 2026-12-04T13:08:02.262Z stopped",
        ]
        for text in odd {
            XCTAssertFalse(CrewStop.read(text: text, appLine: appLine).byApp, "\(String(describing: text))")
        }
        // Even a saved line that does not parse is no proof.
        XCTAssertFalse(CrewStop.read(text: "garbage", appLine: "garbage").byApp)
        XCTAssertFalse(CrewStop.read(text: "", appLine: "").byApp)
        XCTAssertEqual(CrewStop.read(text: "stopped\n", appLine: nil), CrewStop(at: nil, word: "", byApp: false))
    }

    func testAKitLineWithNoWordStillParsesItsTime() {
        let stop = CrewStop.read(text: "stopped 2026-12-04T13:08:02Z\n", appLine: nil)
        XCTAssertEqual(stop.at, crewDate("2026-12-04T13:08:02.000Z"))
        XCTAssertEqual(stop.word, "")
    }

    func testTheWordIsCutToThirtyTwoPrintableCharacters() {
        let long = String(repeating: "a", count: 40)
        XCTAssertEqual(CrewStop.read(text: "stopped 2026-12-04T13:08:02.262Z \(long)", appLine: nil).word.count, 32)
        // A terminal escape and a right-to-left override are not printable.
        let dirty = "ab\u{1B}[31m\u{202E}cd"
        XCTAssertEqual(CrewStop.printable(dirty), "ab[31mcd")
        XCTAssertEqual(CrewStop.printable("\u{7}\u{0}"), "")
    }

    func testTheTimeTakesAZoneAndALocale() {
        let at = crewDate("2026-12-04T13:08:02.262Z")
        XCTAssertEqual(CrewStop.time(at, now: at, timeZone: kolkata, locale: british), "18:38")
        XCTAssertEqual(CrewStop.time(at, now: at, timeZone: TimeZone(identifier: "UTC")!, locale: british), "13:08")
        // A STOP from another day names the day, so it never reads as today's.
        let later = crewDate("2026-12-06T09:00:00.000Z")
        let text = CrewStop.time(at, now: later, timeZone: kolkata, locale: british)
        XCTAssertTrue(text.contains("18:38") && text.contains("4"), text)
        XCTAssertNotEqual(text, "18:38")
    }

    func testTheMonoLineNamesWhenWhyAndWho() {
        let at = crewDate("2026-12-04T13:08:02.262Z")
        let line = CrewStop.read(text: kitLine, appLine: nil).summary(now: at, timeZone: kolkata, locale: british)
        XCTAssertEqual(line, "Stopped 18:38 \u{B7} account-pin \u{B7} set outside this app")
        let none = CrewStop(at: nil, word: "", byApp: false).summary(now: at, timeZone: kolkata, locale: british)
        XCTAssertEqual(none, "Stopped \u{B7} set outside this app")
    }
}
