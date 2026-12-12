import AppKit
import XCTest
@testable import WhisperMaster

/// The recovery slot: the words of a cancelled dictation, in memory for 10 minutes, read by the
/// notch band and by one tray row. Every `cancelCapture` source fills the same slot.
@MainActor
final class CancelledSlotTests: XCTestCase {
    private let words = "send the draft to Priya"

    private func viewModel() -> DictationViewModel {
        DictationViewModel(
            state: AppState(), microphoneCapture: MicrophoneCaptureService(),
            permissionsManager: PermissionsManager(), transcriber: SlowFakeTranscriber(),
            textInjector: TextInjector())
    }

    /// A live recording that already heard `words`.
    private func recording(_ words: String?) -> DictationViewModel {
        let viewModel = viewModel()
        viewModel.state.phase = .recording
        if let words {
            viewModel.applyTranscriptUpdate(
                StreamingTranscriptUpdate(
                    partialText: "", confirmedText: words, latestText: words, isConfirmed: true, confidence: 1))
        }
        return viewModel
    }

    private func keepingTheClipboard(_ body: () async throws -> Void) async rethrows {
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let saved { pasteboard.setString(saved, forType: .string) }
        }
        try await body()
    }

    override func tearDown() {
        AppClock.pinned = nil
        super.tearDown()
    }

    // MARK: - Lifetime, with an injected clock

    func testTheSlotLivesTenMinutes() {
        XCTAssertEqual(CancelledSlot.lifetime, 600)
        let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
        let slot = CancelledSlot(text: words, at: t0)
        XCTAssertEqual(slot.words(at: t0), words)
        XCTAssertEqual(slot.words(at: t0.addingTimeInterval(599.9)), words)
        XCTAssertNil(slot.words(at: t0.addingTimeInterval(600)))
        XCTAssertNil(slot.words(at: t0.addingTimeInterval(3_600)))
    }

    func testTheStateReadsTheSlotOnTheAppClock() {
        let t0 = Date()
        AppClock.pinned = t0
        let state = AppState()
        state.cancelledSlot = CancelledSlot(text: words, at: t0)
        XCTAssertEqual(state.cancelledText, words)
        AppClock.pinned = t0.addingTimeInterval(599)
        XCTAssertEqual(state.cancelledText, words)
        AppClock.pinned = t0.addingTimeInterval(600)
        XCTAssertNil(state.cancelledText)
    }

    /// An expired slot is emptied on the 0.5 s tick, so the words do not sit in memory past 10 minutes.
    func testTheTickEmptiesAnExpiredSlotAndOnlyThen() {
        let t0 = Date()
        AppClock.pinned = t0
        let state = AppState()
        state.cancelledSlot = CancelledSlot(text: words, at: t0)
        AppClock.pinned = t0.addingTimeInterval(599)
        state.holdTimedBanners()
        XCTAssertNotNil(state.cancelledSlot)
        AppClock.pinned = t0.addingTimeInterval(601)
        state.holdTimedBanners()
        XCTAssertNil(state.cancelledSlot)
    }

    /// The band holds 6 s and goes. The words stay: the tray row is the way back.
    func testTheBandEndsAtSixSecondsAndTheSlotOutlivesIt() {
        let t0 = Date()
        AppClock.pinned = t0
        let viewModel = recording(words)
        viewModel.cancelCapture(source: .escape)
        let state = viewModel.state
        XCTAssertEqual(state.notchBand, .cancelled)
        AppClock.pinned = t0.addingTimeInterval(AppState.cancelledWindow)
        state.holdTimedBanners()
        XCTAssertNotEqual(state.notchBand, .cancelled)
        XCTAssertNil(state.cancelledAt)
        XCTAssertEqual(state.cancelledText, words)
        AppClock.pinned = t0.addingTimeInterval(AppState.cancelledWindow + 300)
        state.holdTimedBanners()
        XCTAssertEqual(state.cancelledText, words, "five minutes in")
        AppClock.pinned = t0.addingTimeInterval(CancelledSlot.lifetime)
        state.holdTimedBanners()
        XCTAssertNil(state.cancelledSlot)
    }

    func testTheNextCancelReplacesTheSlot() {
        let t0 = Date()
        AppClock.pinned = t0
        let viewModel = recording("the first words")
        viewModel.cancelCapture(source: .bar)
        XCTAssertEqual(viewModel.state.cancelledText, "the first words")

        AppClock.pinned = t0.addingTimeInterval(120)
        viewModel.state.phase = .recording
        viewModel.applyTranscriptUpdate(
            StreamingTranscriptUpdate(
                partialText: "", confirmedText: "the second words", latestText: "the second words",
                isConfirmed: true, confidence: 1))
        viewModel.cancelCapture(source: .escape)
        XCTAssertEqual(viewModel.state.cancelledText, "the second words")
        XCTAssertEqual(viewModel.state.cancelledSlot?.at, t0.addingTimeInterval(120), "the 10 minutes start again")
    }

    /// A cancel with no words is a beat, not a slot. The earlier words are still the slot's.
    func testACancelWithNoWordsLeavesTheSlotAlone() {
        let viewModel = recording("the first words")
        viewModel.cancelCapture(source: .bar)
        viewModel.state.phase = .recording
        viewModel.cancelCapture(source: .escape)
        XCTAssertEqual(viewModel.state.cancelledText, "the first words")
        XCTAssertEqual(viewModel.state.commandConfirmation, "Cancelled")
    }

    // MARK: - One behavior for the x and for Esc

    func testTheXAndEscFillTheSlotAndTheBandTheSameWay() async {
        await keepingTheClipboard {
            for source in [DictationViewModel.CancelSource.bar, .escape] {
                let sentinel = "clipboard before \(UUID())"
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(sentinel, forType: .string)

                let viewModel = recording(words)
                let historyBefore = viewModel.state.history.count
                let tracesBefore = viewModel.state.traces.dictation.count
                viewModel.cancelCapture(source: source)
                let state = viewModel.state

                XCTAssertEqual(state.phase, .idle, "\(source)")
                XCTAssertEqual(state.cancelledText, words, "\(source)")
                XCTAssertEqual(state.notchBand, .cancelled, "\(source)")
                XCTAssertNotNil(state.cancelledAt, "\(source)")
                XCTAssertEqual(state.history.count, historyBefore, "\(source): not in history")
                XCTAssertEqual(state.traces.dictation.count, tracesBefore, "\(source): not in Traces")
                XCTAssertEqual(
                    NSPasteboard.general.string(forType: .string), sentinel, "\(source): not on the clipboard")
                XCTAssertNil(state.undeliveredText, "\(source)")
            }
        }
    }

    func testEscOutsideARecordingDoesNothing() {
        let viewModel = viewModel()
        for phase in [RecordingPhase.idle, .preparingModels, .stopping] {
            viewModel.state.phase = phase
            viewModel.cancelCapture(source: .escape)
            XCTAssertEqual(viewModel.state.phase, phase)
            XCTAssertNil(viewModel.state.cancelledSlot)
        }
    }

    // MARK: - Keep text, a new dictation, quit

    /// Keep text takes the band down and puts the words on the clipboard, as before. The slot stays,
    /// so the tray row still works.
    func testKeepTextTakesTheBandDownAndLeavesTheSlot() async {
        await keepingTheClipboard {
            let kept = "send the draft to Priya \(UUID())"
            let viewModel = recording(kept)
            viewModel.cancelCapture(source: .escape)
            viewModel.keepCancelledText()

            XCTAssertNil(viewModel.state.cancelledAt)
            XCTAssertNotEqual(viewModel.state.notchBand, .cancelled)
            XCTAssertEqual(viewModel.state.cancelledText, kept)
            XCTAssertEqual(viewModel.state.undeliveredText, kept)
            XCTAssertEqual(NSPasteboard.general.string(forType: .string), kept)
        }
    }

    /// A new dictation takes the band back and leaves the words in the slot. `startRecording` needs
    /// the microphone and the engine, so this reads the source.
    func testANewDictationTakesTheBandAndNotTheSlot() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(
            contentsOf: root.appendingPathComponent("Sources/WhisperMaster/App/DictationViewModel.swift"),
            encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "func startRecording("))
        let end = try XCTUnwrap(text.range(of: "\n    func ", range: start.upperBound..<text.endIndex))
        let body = text[start.upperBound..<end.lowerBound]
        XCTAssertTrue(body.contains("state.cancelledAt = nil"))
        XCTAssertFalse(body.contains("cancelledSlot"), "the next dictation does not empty the slot")
    }

    // MARK: - The tray row

    func testTheTrayRowShowsWhileTheSlotLives() throws {
        let t0 = Date()
        AppClock.pinned = t0
        let state = AppState()
        XCTAssertNil(state.cancelledTrayRowTitle)
        state.cancelledSlot = CancelledSlot(text: words, at: t0)
        XCTAssertEqual(state.cancelledTrayRowTitle, "Cancelled dictation, Copy")
        XCTAssertFalse(try XCTUnwrap(state.cancelledTrayRowTitle).contains("Priya"), "the row shows no words")
        AppClock.pinned = t0.addingTimeInterval(599)
        XCTAssertNotNil(state.cancelledTrayRowTitle)
        AppClock.pinned = t0.addingTimeInterval(600)
        XCTAssertNil(state.cancelledTrayRowTitle)
    }

    func testCopyOnTheTrayRowPutsTheWordsOnTheClipboardAndKeepsTheSlot() async {
        await keepingTheClipboard {
            let copied = "send the draft to Priya \(UUID())"
            let viewModel = recording(copied)
            viewModel.cancelCapture(source: .escape)
            NSPasteboard.general.clearContents()
            XCTAssertNil(NSPasteboard.general.string(forType: .string), "the cancel did not copy")

            viewModel.copyCancelledWords()
            XCTAssertEqual(NSPasteboard.general.string(forType: .string), copied)
            NSPasteboard.general.clearContents()
            viewModel.copyCancelledWords()
            XCTAssertEqual(NSPasteboard.general.string(forType: .string), copied, "a second Copy works too")
            XCTAssertEqual(viewModel.state.cancelledText, copied)
        }
    }

    func testCopyWithAnEmptySlotLeavesTheClipboardAlone() async {
        await keepingTheClipboard {
            let sentinel = "clipboard before \(UUID())"
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(sentinel, forType: .string)
            viewModel().copyCancelledWords()
            XCTAssertEqual(NSPasteboard.general.string(forType: .string), sentinel)
        }
    }
}

extension CancelledSlotTests {
    /// An Option or Command release can stop the capture before the Esc the tap took reaches the
    /// main queue. That Esc still cancels: the stop in flight files its words and types nothing.
    func testAnEscThatLosesTheRaceToTheReleaseMarksTheStop() {
        let stopping = viewModel()
        stopping.state.phase = .stopping
        stopping.cancelCapture(source: .bar)
        XCTAssertFalse(stopping.escapeAfterStop)
        stopping.cancelCapture(source: .escape)
        XCTAssertTrue(stopping.escapeAfterStop)
        XCTAssertEqual(stopping.state.phase, .stopping)
        // At idle an Esc never reached the tap's rule, so nothing is marked.
        let idle = viewModel()
        idle.cancelCapture(source: .escape)
        XCTAssertFalse(idle.escapeAfterStop)
    }

    func testClearHistoryEmptiesTheSlot() {
        let state = AppState()
        state.cancelledSlot = CancelledSlot(text: words, at: Date())
        state.cancelledAt = Date()
        state.clearHistory()
        XCTAssertNil(state.cancelledSlot)
        XCTAssertNil(state.cancelledAt)
    }
}
