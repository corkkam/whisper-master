import XCTest

@testable import WhisperMaster

final class CrewPrefsTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        suite = "crew-prefs-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testNothingSavedGivesTheDefaults() {
        let prefs = CrewPrefs.load(defaults)
        XCTAssertNil(prefs.project)
        XCTAssertEqual(prefs.projects, [])
        XCTAssertEqual(prefs.depth, .standard)
        XCTAssertEqual(prefs.tellMe, .notch)
        XCTAssertEqual(prefs.dismissed, [])
    }

    func testItRoundTripsThroughOneKey() {
        var prefs = CrewPrefs()
        prefs.project = "/a"
        prefs.projects = ["/a", "/b"]
        prefs.depth = .deep
        prefs.tellMe = .notchAndVoice
        prefs.dismiss("t-1")
        prefs.dismiss("t-2")
        prefs.save(defaults)
        XCTAssertEqual(CrewPrefs.load(defaults), prefs)
        XCTAssertEqual(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("WhisperMaster.") },
                       [CrewPrefs.defaultsKey], "one key")
    }

    func testUnknownKeysAndBadValuesAreIgnored() {
        let text = #"{"project":"/a","future":{"x":1},"depth":"turbo","dismissed":"nope","projects":[1,2]}"#
        defaults.set(Data(text.utf8), forKey: CrewPrefs.defaultsKey)
        let prefs = CrewPrefs.load(defaults)
        XCTAssertEqual(prefs.project, "/a")
        XCTAssertEqual(prefs.depth, .standard, "an unknown depth is Standard")
        XCTAssertEqual(prefs.dismissed, [])
        XCTAssertEqual(prefs.projects, [])
        defaults.set(Data("not json".utf8), forKey: CrewPrefs.defaultsKey)
        XCTAssertEqual(CrewPrefs.load(defaults), CrewPrefs())
    }

    /// A blob from before Tell me, and a value that no build knows, load with the default.
    func testAnOldBlobLoadsWithTheNotchAndAnUnknownTellMeIsTheNotch() {
        defaults.set(Data(#"{"project":"/a","depth":"deep","dismissed":["t-1"]}"#.utf8), forKey: CrewPrefs.defaultsKey)
        var prefs = CrewPrefs.load(defaults)
        XCTAssertEqual(prefs.tellMe, .notch)
        XCTAssertEqual(prefs.depth, .deep)
        XCTAssertEqual(prefs.dismissed, ["t-1"])
        for blob in [#"{"tellMe":"shout"}"#, #"{"tellMe":7}"#, #"{"tellMe":null}"#] {
            defaults.set(Data(blob.utf8), forKey: CrewPrefs.defaultsKey)
            XCTAssertEqual(CrewPrefs.load(defaults).tellMe, .notch, blob)
        }
        prefs.tellMe = .quiet
        prefs.save(defaults)
        XCTAssertEqual(CrewPrefs.load(defaults).tellMe, .quiet)
    }

    func testDismissedKeepsTheNewestFifty() {
        var prefs = CrewPrefs()
        for index in 0..<60 { prefs.dismiss("t-\(index)") }
        XCTAssertEqual(prefs.dismissed.count, 50)
        XCTAssertEqual(prefs.dismissed.first, "t-10")
        XCTAssertEqual(prefs.dismissed.last, "t-59")
        // A file that holds more is cut on load too.
        let many = (0..<80).map { "\"t-\($0)\"" }.joined(separator: ",")
        defaults.set(Data("{\"dismissed\":[\(many)]}".utf8), forKey: CrewPrefs.defaultsKey)
        let loaded = CrewPrefs.load(defaults)
        XCTAssertEqual(loaded.dismissed.count, 50)
        XCTAssertEqual(loaded.dismissed.last, "t-79")
    }

    func testDismissingAgainMovesTheIdToTheEndAndRestoreRemovesIt() {
        var prefs = CrewPrefs()
        prefs.dismiss("a")
        prefs.dismiss("b")
        prefs.dismiss("a")
        XCTAssertEqual(prefs.dismissed, ["b", "a"])
        prefs.restore("b")
        XCTAssertEqual(prefs.dismissed, ["a"])
        prefs.restore("missing")
        XCTAssertEqual(prefs.dismissed, ["a"])
    }

    func testDepthFlags() {
        XCTAssertEqual(CrewDepth.allCases, [.quick, .standard, .deep])
        XCTAssertEqual(CrewDepth.quick.flags, ["--model", "sonnet", "--effort", "low", "--max-usd", "1.0"])
        XCTAssertEqual(CrewDepth.standard.flags, [])
        XCTAssertEqual(CrewDepth.deep.flags, ["--effort", "xhigh"])
        XCTAssertEqual(CrewDepth.quick.continuedFlags, ["--model", "sonnet", "--effort", "low"])
        XCTAssertEqual(CrewDepth.standard.continuedFlags, [])
        XCTAssertEqual(CrewDepth.deep.continuedFlags, ["--effort", "xhigh"])
        XCTAssertEqual(CrewDepth.deep.title, "Deep")
    }
}
