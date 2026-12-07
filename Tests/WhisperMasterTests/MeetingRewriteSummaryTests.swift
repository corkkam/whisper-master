import XCTest

@testable import WhisperMaster

/// `MeetingController.rewriteSummary`: when it refuses, what it writes, and what it leaves alone.
/// The model is replaced by a scripted runner, so nothing here loads one.
@MainActor
final class MeetingRewriteSummaryTests: XCTestCase {
    private let words = (1...40).map { "word\($0)" }.joined(separator: " ")
    private var transcript: String { "[00:01] You: \(words)" }

    /// `MeetingController.state` is weak, so the test holds it.
    private var state: AppState!

    private func setUp(runner: @escaping MeetingController.SummaryRunner) -> (MeetingController, NotesStore) {
        let state = AppState()
        self.state = state
        state.notesStore.persistenceEnabled = false
        let controller = MeetingController()
        controller.state = state
        controller.summaryRunner = runner
        return (controller, state.notesStore)
    }

    private func failedNote(own: String = "", transcript: String?) -> Note {
        let body = MeetingNotesGenerator.notesFailedBody(ownNotes: own, warning: nil, hasAudio: false)
        return Note(title: "Weekly sync", body: body, transcript: transcript)
    }

    func testItRefusesWithNoTranscriptTooLittleSpeechAGoneNoteOrAPassRunning() async {
        let (controller, store) = setUp { _, _ in .notes("## Summary\nS") }
        let noTranscript = failedNote(transcript: nil)
        let short = failedNote(transcript: "[00:01] You: only a few words")
        let fine = failedNote(transcript: transcript)
        [noTranscript, short, fine].forEach(store.upsertNote)
        XCTAssertNil(controller.rewriteSummary(noteID: noTranscript.id))
        XCTAssertNil(controller.rewriteSummary(noteID: short.id))
        XCTAssertNil(controller.rewriteSummary(noteID: UUID()))
        XCTAssertTrue(controller.inFlightIDs.isEmpty, "a refusal starts nothing")

        let first = controller.rewriteSummary(noteID: fine.id)
        XCTAssertNotNil(first)
        XCTAssertNil(controller.rewriteSummary(noteID: fine.id), "one pass at a time for one note")
        await first?.value
        XCTAssertTrue(controller.inFlightIDs.isEmpty)
        for note in [noTranscript, short] {
            XCTAssertEqual(store.notes.first { $0.id == note.id }?.body, note.body, "a refusal leaves the body")
        }
    }

    func testANotesAnswerReplacesTheBodyAndKeepsTheOwnNotesTypedMeanwhile() async throws {
        let (controller, store) = setUp { _, _ in .notes("## Summary\nS") }
        let note = failedNote(own: "first draft", transcript: transcript)
        store.upsertNote(note)
        let task = try XCTUnwrap(controller.rewriteSummary(noteID: note.id))
        // Typed while the pass runs: the write reads the block when it lands.
        store.updateNote(note.id) { $0.body = MeetingNoteReader.replacingOwnNotes(body: $0.body, with: "typed meanwhile") }
        await task.value
        XCTAssertEqual(store.notes.first { $0.id == note.id }?.body,
                       "## Summary\nS\n\n\(MeetingNotesGenerator.notesFooter)\n\n## My notes\ntyped meanwhile")
        XCTAssertNil(controller.summaryNotice[note.id])
    }

    func testANotesAnswerKeepsTheLowConfidenceWarningOfTheBodyItReplaces() async throws {
        let (controller, store) = setUp { _, _ in .notes("## Summary\nS") }
        var note = failedNote(transcript: transcript)
        note.body = MeetingNotesGenerator.notesFailedBody(
            ownNotes: "", warning: MeetingNotesGenerator.lowConfidenceNotice, hasAudio: false)
        store.upsertNote(note)
        await controller.rewriteSummary(noteID: note.id)?.value
        let body = try XCTUnwrap(store.notes.first { $0.id == note.id }?.body)
        XCTAssertTrue(body.hasPrefix(MeetingNotesGenerator.lowConfidenceNotice + "\n\n## Summary"), body)
    }

    func testAFailedOrEmptyAnswerLeavesTheBodyByteIdenticalAndSaysOneSentence() async throws {
        for (outcome, sentence) in [
            (MeetingNotesGenerator.Outcome.failed, MeetingController.rewriteFailedNotice),
            (.nothingClear, MeetingController.rewriteNothingClearNotice),
        ] {
            let (controller, store) = setUp { _, _ in outcome }
            let note = failedNote(own: "keep me", transcript: transcript)
            store.upsertNote(note)
            let before = try XCTUnwrap(store.notes.first { $0.id == note.id })
            await controller.rewriteSummary(noteID: note.id)?.value
            let after = try XCTUnwrap(store.notes.first { $0.id == note.id })
            XCTAssertEqual(after.body, before.body)
            XCTAssertEqual(after.updatedAt, before.updatedAt, "nothing was written")
            XCTAssertEqual(controller.summaryNotice[note.id], sentence)
            // The next try clears the sentence.
            controller.summaryRunner = { _, _ in .notes("## Summary\nS") }
            await controller.rewriteSummary(noteID: note.id)?.value
            XCTAssertNil(controller.summaryNotice[note.id])
        }
    }

    func testPassesRunOneAtATimeAndReportTheirPart() async throws {
        let log = Log()
        let (controller, store) = setUp { transcript, progress in
            let name = transcript.contains("other") ? "B" : "A"
            log.add("start \(name)")
            progress(2, 7)
            try? await Task.sleep(nanoseconds: 80_000_000)
            log.add("end \(name)")
            return .notes("## Summary\nS")
        }
        let a = failedNote(transcript: transcript)
        let b = failedNote(transcript: "[00:01] You: " + words.replacingOccurrences(of: "word", with: "other"))
        store.upsertNote(a)
        store.upsertNote(b)
        let first = try XCTUnwrap(controller.rewriteSummary(noteID: a.id))
        let second = try XCTUnwrap(controller.rewriteSummary(noteID: b.id))
        XCTAssertEqual(controller.inFlightIDs, [a.id, b.id])
        var sawPart = false
        var tries = 0
        while !sawPart && tries < 100 {
            tries += 1
            try? await Task.sleep(nanoseconds: 5_000_000)
            sawPart = controller.summaryProgress[a.id] == .init(index: 2, total: 7)
        }
        XCTAssertTrue(sawPart, "the view reads the part from the controller")
        await first.value
        await second.value
        XCTAssertEqual(log.events, ["start A", "end A", "start B", "end B"])
        XCTAssertTrue(controller.inFlightIDs.isEmpty)
        XCTAssertTrue(controller.summaryProgress.isEmpty)
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ event: String) { lock.withLock { items.append(event) } }
        var events: [String] { lock.withLock { items } }
    }
}
