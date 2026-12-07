import XCTest

@testable import WhisperMaster

/// `CrewPin`: the one reading of `budget.config_dir` that the chip, the composer and the refusal share.
final class CrewPinTests: XCTestCase {
    private func read(_ json: String?) -> CrewPin { CrewPin.read(json.map { Data($0.utf8) }) }

    func testAFolderIsAPin() {
        XCTAssertEqual(read(#"{"budget":{"config_dir":"~/.claude-shob"}}"#), .set("~/.claude-shob"))
        XCTAssertEqual(read(#"{"budget":{"config_dir":"/Users/me/.claude-work","cap":1}}"#), .set("/Users/me/.claude-work"))
        XCTAssertEqual(read(#"{"budget":{"config_dir":"/no/such/folder"}}"#), .set("/no/such/folder"),
                       "the kit checks that the folder exists, not the app")
    }

    func testEverythingThatNamesNoFolderIsUnset() {
        let unset = [
            #"{"agents":[]}"#,
            #"{"budget":{}}"#,
            #"{"budget":{"config_dir":null}}"#,
            #"{"budget":{"config_dir":""}}"#,
            #"{"budget":{"config_dir":"   "}}"#,
            #"{"budget":{"config_dir":7}}"#,
            #"{"budget":{"config_dir":["~/.claude"]}}"#,
            #"{"budget":null}"#,
            #"{"budget":"~/.claude-shob"}"#,
        ]
        for json in unset { XCTAssertEqual(read(json), .unset, json) }
    }

    func testNoFileOrNoObjectIsUnknownAndTheKitRefusesOnItsOwn() {
        XCTAssertEqual(read(nil), .unknown)
        XCTAssertEqual(read(""), .unknown)
        XCTAssertEqual(read("{not json"), .unknown)
        XCTAssertEqual(read("[]"), .unknown)
        XCTAssertEqual(read(#""~/.claude""#), .unknown)
    }

    /// `_folder_label` in the kit's `config.py`: the last part, no leading dot, no `claude-`.
    func testTheLabelPortsTheKitsFolderLabel() {
        XCTAssertEqual(CrewPin.set("~/.claude-shob").label, "shob")
        XCTAssertEqual(CrewPin.set("/Users/me/.claude-shob/").label, "shob", "a trailing slash is dropped")
        XCTAssertEqual(CrewPin.set(".claude").label, "claude")
        XCTAssertEqual(CrewPin.set("/Users/me/work").label, "work")
        XCTAssertEqual(CrewPin.set("/Users/me/claude-work").label, "work")
        XCTAssertEqual(CrewPin.set("/").label, "/", "no name: the text itself")
        XCTAssertNil(CrewPin.unset.label)
        XCTAssertNil(CrewPin.unknown.label)
    }

    func testTheCopyTextStartsWithCdAndEndsWithASpace() {
        let text = CrewShell.pinCommand(project: "/Users/me/code/typing-sucks", shim: "/Users/me/.crew/bin/crew")
        XCTAssertEqual(text, "cd '/Users/me/code/typing-sucks' && '/Users/me/.crew/bin/crew' config set config_dir ")
        XCTAssertTrue(text.hasSuffix(" "))
        for bad in ["<", ">", "`"] { XCTAssertFalse(text.contains(bad), bad) }
    }

    func testTheQuoteHandlesASpaceAndAnApostrophe() {
        XCTAssertEqual(CrewShell.quote("/a b/c"), "'/a b/c'")
        XCTAssertEqual(CrewShell.quote("/Users/o'neil/proj"), "'/Users/o'\\''neil/proj'")
        let text = CrewShell.pinCommand(project: "/Users/o'neil/my project", shim: "/Users/o'neil/.crew/bin/crew")
        XCTAssertEqual(text, "cd '/Users/o'\\''neil/my project' && '/Users/o'\\''neil/.crew/bin/crew' config set config_dir ")
        XCTAssertEqual(CrewShell.resumeCommand(shim: "/Users/me/.crew/bin/crew"), "'/Users/me/.crew/bin/crew' resume --global")
    }
}
