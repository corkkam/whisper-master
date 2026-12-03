import XCTest

@testable import WhisperMaster

/// The pure parts of the notes pass: the speech gate, the confidence warning, the
/// note bodies and the prompt shape. The map-reduce tests are in
/// `MeetingNotesGeneratorTests` (MeetingTranscriptTests.swift).
final class MeetingNotesPolicyTests: XCTestCase {
    private func words(_ count: Int) -> String {
        (0..<count).map { "w\($0)" }.joined(separator: " ")
    }

    /// A rendered transcript with two turns and `count` spoken words in all.
    private func transcript(words count: Int) -> String {
        "[00:01] You: \(words(count / 2))\n\n[1:03:12] Others: \(words(count - count / 2))"
    }

    func testSpeechWordCountSkipsTimestampsAndLabels() {
        XCTAssertEqual(MeetingNotesGenerator.speechWordCount(transcript(words: 10)), 10)
        XCTAssertEqual(MeetingNotesGenerator.speechWordCount("[03:12] You: hello there"), 2)
        XCTAssertEqual(MeetingNotesGenerator.speechWordCount(""), 0)
        // A label or a bracket inside a turn is speech.
        XCTAssertEqual(MeetingNotesGenerator.speechWordCount("[00:01] Others: you said You: [x]"), 4)
    }

    func testTheGateOpensAt30WordsOfSpeech() {
        XCTAssertFalse(MeetingNotesGenerator.hasEnoughSpeech(transcript(words: 29)))
        XCTAssertTrue(MeetingNotesGenerator.hasEnoughSpeech(transcript(words: 30)))
        // 29 words of speech plus 4 label and timestamp tokens must not pass.
        XCTAssertGreaterThanOrEqual(transcript(words: 29).split(whereSeparator: \.isWhitespace).count, 30)
        XCTAssertFalse(MeetingNotesGenerator.hasEnoughSpeech(""))
    }

    func testTheWarningStartsBelowTheCut() {
        XCTAssertEqual(MeetingNotesGenerator.lowConfidenceWarning(meanConfidence: 0.77),
                       MeetingNotesGenerator.lowConfidenceNotice)
        XCTAssertNil(MeetingNotesGenerator.lowConfidenceWarning(meanConfidence: 0.78))
        XCTAssertNil(MeetingNotesGenerator.lowConfidenceWarning(meanConfidence: nil))
        XCTAssertNotNil(MeetingNotesGenerator.lowConfidenceWarning(meanConfidence: 0.73))
        XCTAssertNil(MeetingNotesGenerator.lowConfidenceWarning(meanConfidence: 0.94))
    }

    func testShortAndFailedBodiesKeepTheOwnNotes() {
        let saved = "The transcript and recording are saved on the Mac that recorded this meeting."
        XCTAssertEqual(MeetingNotesGenerator.shortTranscriptBody(ownNotes: "", hasAudio: true),
                       "Too little speech was recognised to write notes. " + saved)
        XCTAssertEqual(MeetingNotesGenerator.notesFailedBody(ownNotes: "  call Priya \n", warning: nil, hasAudio: true),
                       "Notes could not be written. " + saved + "\n\n## My notes\ncall Priya")
    }

    func testTheBodiesNameOnlyWhatIsSaved() {
        // A recording that failed to mix is not saved, so the body must not say it is.
        let saved = "The transcript is saved on the Mac that recorded this meeting."
        XCTAssertEqual(MeetingNotesGenerator.shortTranscriptBody(ownNotes: "", hasAudio: false),
                       "Too little speech was recognised to write notes. " + saved)
        XCTAssertEqual(MeetingNotesGenerator.notesFailedBody(ownNotes: "", warning: nil, hasAudio: false),
                       "Notes could not be written. " + saved)
    }

    func testAnEmptyResultHasItsOwnCopyAndKeepsTheWarning() {
        let warning = MeetingNotesGenerator.lowConfidenceNotice
        let saved = "The transcript and recording are saved on the Mac that recorded this meeting."
        XCTAssertEqual(MeetingNotesGenerator.nothingClearBody(ownNotes: "", warning: warning, hasAudio: true),
                       warning + "\n\nNothing in the speech was clear enough to note. " + saved)
        XCTAssertEqual(MeetingNotesGenerator.notesFailedBody(ownNotes: "", warning: warning, hasAudio: true),
                       warning + "\n\nNotes could not be written. " + saved)
    }

    func testStoredCopyDoesNotNameThisMacOrAButton() {
        // The body syncs; the transcript and recording do not.
        let stored = [MeetingNotesGenerator.lowConfidenceNotice, MeetingNotesGenerator.notesFooter,
                      MeetingNotesGenerator.shortTranscriptBody(ownNotes: "", hasAudio: true),
                      MeetingNotesGenerator.notesFailedBody(ownNotes: "", warning: nil, hasAudio: true),
                      MeetingNotesGenerator.nothingClearBody(ownNotes: "", warning: nil, hasAudio: true)]
        for text in stored {
            XCTAssertFalse(text.contains("this Mac"), text)
            XCTAssertFalse(text.contains("What I heard"), text)
        }
    }

    func testFinalBodyPutsTheWarningFirstAndTheFooterAfterTheNotes() {
        let warning = MeetingNotesGenerator.lowConfidenceNotice
        XCTAssertEqual(MeetingNotesGenerator.finalBody(notes: "## Summary\nShipped.\n", warning: warning),
                       warning + "\n\n## Summary\nShipped.\n\n" + MeetingNotesGenerator.notesFooter)
        XCTAssertEqual(MeetingNotesGenerator.finalBody(notes: "## Summary\nShipped.", warning: nil),
                       "## Summary\nShipped.\n\n" + MeetingNotesGenerator.notesFooter)
    }

    func testFinalBodyKeepsTheFooterAboveMyNotes() {
        let notes = MeetingNotesGenerator.appendingOwnNotes("## Summary\nShipped.", "call Priya")
        XCTAssertEqual(MeetingNotesGenerator.finalBody(notes: notes, warning: nil),
                       "## Summary\nShipped.\n\n" + MeetingNotesGenerator.notesFooter
                       + "\n\n## My notes\ncall Priya")
    }

    func testReducePromptKeepsTheSectionsAndAllowsNone() {
        let prompt = MeetingNotesGenerator.reduceSystem
        let order = ["## Summary", "## Decisions", "## Action items", "## Key points"]
            .map { prompt.range(of: $0)?.lowerBound }
        XCTAssertFalse(order.contains { $0 == nil })
        XCTAssertEqual(order.compactMap { $0 }, order.compactMap { $0 }.sorted())
        XCTAssertTrue(prompt.contains("\"- None\" under Decisions"))
        XCTAssertTrue(prompt.contains("\"- None\" under Action items"))
        XCTAssertTrue(prompt.contains("Never invent an owner"))
    }
}
