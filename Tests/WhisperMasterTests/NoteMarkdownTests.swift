import XCTest

@testable import WhisperMaster

/// The Markdown-lite that a note card uses. The model writes a meeting note in these
/// shapes, so the rules here decide whether a card opens with "Summary" or "## Summary".
final class NoteMarkdownTests: XCTestCase {
    typealias Line = NoteMarkdown.Line

    func testAHeadingLosesItsHashMarks() {
        XCTAssertEqual(NoteMarkdown.classify("## Summary"), Line.heading("Summary"))
        XCTAssertEqual(NoteMarkdown.classify("# Title"), Line.heading("Title"))
        XCTAssertEqual(NoteMarkdown.classify("###### Six"), Line.heading("Six"))
    }

    func testHashesWithoutASpaceOrPastSixAreText() {
        XCTAssertEqual(NoteMarkdown.classify("#tag"), Line.text("#tag"))
        XCTAssertEqual(NoteMarkdown.classify("#"), Line.text("#"))
        XCTAssertEqual(NoteMarkdown.classify("####### seven"), Line.text("####### seven"))
    }

    func testTasksKeepTheirState() {
        XCTAssertEqual(NoteMarkdown.classify("- [ ] You: send the deck"),
                       Line.task(done: false, text: "You: send the deck"))
        XCTAssertEqual(NoteMarkdown.classify("- [x] booked"), Line.task(done: true, text: "booked"))
        XCTAssertEqual(NoteMarkdown.classify("- [X] booked"), Line.task(done: true, text: "booked"))
    }

    func testABoxWithNoGapIsABullet() {
        XCTAssertEqual(NoteMarkdown.classify("- [ ]x"), Line.bullet("[ ]x"))
    }

    func testBulletsAndIndent() {
        XCTAssertEqual(NoteMarkdown.classify("- None"), Line.bullet("None"))
        XCTAssertEqual(NoteMarkdown.classify("* star"), Line.bullet("star"))
        XCTAssertEqual(NoteMarkdown.classify("    - nested"), Line.bullet("nested"))
    }

    func testBoldLineAndBareDashAreText() {
        XCTAssertEqual(NoteMarkdown.classify("**Summary**"), Line.text("**Summary**"))
        XCTAssertEqual(NoteMarkdown.classify("-"), Line.text("-"))
    }

    func testBlank() {
        XCTAssertEqual(NoteMarkdown.classify("   "), Line.blank)
    }

    func testAttributedBodyHasNoMarksAndNoBlankLines() {
        let body = "## Summary\r\nWe **shipped** it.\n\n- [ ] You: send the deck\n- [x] booked\n- None"
        XCTAssertEqual(String(NoteMarkdown.attributed(body).characters),
                       "Summary\nWe shipped it.\n☐  You: send the deck\n☑  booked\n•  None")
    }

    func testAPlainNoteReadsAsItDid() {
        XCTAssertEqual(String(NoteMarkdown.attributed("buy milk\nand eggs").characters),
                       "buy milk\nand eggs")
        XCTAssertTrue(NoteMarkdown.attributed(" \n\n ").characters.isEmpty)
    }

    func testALinkKeepsItsTextButNotItsTarget() {
        let out = NoteMarkdown.attributed("- see [the plan](https://example.com/x)")
        XCTAssertEqual(String(out.characters), "•  see the plan")
        XCTAssertTrue(out.runs.allSatisfy { $0.link == nil })
    }
}
