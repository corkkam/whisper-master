import XCTest
@testable import WhisperMaster

/// Stopping a meeting from the notch takes two steps: a click on the dot opens the band, and a
/// click on "Stop and save notes" stops. These pin the words, Escape, and what Stop calls. The
/// ladder, the clicks and the 8 s clock are in `NotchBandTests`.
@MainActor
final class NotchMeetingStopTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var sessions: [MeetingSession] = []

    override func setUp() {
        super.setUp()
        AppClock.pinned = now
    }

    override func tearDown() {
        for session in sessions { session.discardForTermination() }
        sessions.removeAll()
        AppClock.pinned = nil
        super.tearDown()
    }

    /// A state with a meeting that began 12 minutes ago. `MeetingController` holds its state weakly, so
    /// the caller keeps the returned value.
    private func capturing(_ given: AppState? = nil) -> AppState {
        let state = given ?? AppState()
        state.notesStore.persistenceEnabled = false
        state.meetings.seedStateForTesting(state)
        let session = MeetingSession(
            call: DetectedCall(name: "Google Meet", bundleFamily: "com.google.Chrome",
                               calendarTitle: "Weekly sync"),
            now: now.addingTimeInterval(-12 * 60))
        sessions.append(session)
        state.meetings.seedSessionForSnapshot(session)
        return state
    }

    // MARK: - Words

    func testTheBandSaysWhatTheHoverLineSays() {
        XCTAssertEqual(NotchCaptureMarks.headline(minutes: 12), "Recording meeting notes \u{00B7} 12m")
        XCTAssertEqual(NotchCaptureMarks.headline(minutes: 72), "Recording meeting notes \u{00B7} 1h 12m")
        XCTAssertEqual(NotchMeetingStopBanner.title(since: now.addingTimeInterval(-12 * 60), now: now),
                       "Recording meeting notes \u{00B7} 12m")
        XCTAssertEqual(NotchMeetingStopBanner.title(since: now.addingTimeInterval(-59), now: now),
                       "Recording meeting notes \u{00B7} 0m", "whole minutes, never seconds")
    }

    func testTheButtonsReadAsSpecified() {
        XCTAssertEqual(NotchMeetingStopBanner.stopLabel, "Stop and save notes")
        XCTAssertEqual(NotchMeetingStopBanner.showLabel, "Show live notes")
        XCTAssertEqual(NotchMeetingStopBanner.stopFill, .bone, "the primary action")
        XCTAssertEqual(NotchMeetingStopBanner.showFill, .soft, "the secondary action")
    }

    // MARK: - Escape

    func testEscapeClosesTheBandAndNothingElse() {
        let viewModel = DictationViewModel()
        _ = capturing(viewModel.state)
        let state = viewModel.state
        // A staged draft is under the band. Escape closes what is on screen, and the draft waits.
        state.agentDraft = AgentDraft(
            kind: .insertText, text: "Hi",
            app: SelectionReader.FrontApp(bundleID: "com.apple.Notes", name: "Notes", pid: 1),
            selection: nil, copyOnlyReason: nil)
        state.agentDraftAt = AppClock.now
        state.toggleMeetingStop()
        XCTAssertEqual(state.notchBand, .meetingStop)

        XCTAssertTrue(viewModel.handleAssistantEscape())
        XCTAssertNil(state.meetingStopAt)
        XCTAssertNotNil(state.agentDraft, "one Escape does one thing")
        XCTAssertEqual(state.notchBand, .draft)
        XCTAssertTrue(viewModel.handleAssistantEscape(), "the next one drops the draft")
        XCTAssertNil(state.agentDraft)
    }

    func testEscapeWithTheBandClosedLeavesTheMeetingAlone() {
        let viewModel = DictationViewModel()
        _ = capturing(viewModel.state)
        XCTAssertFalse(viewModel.handleAssistantEscape())
        XCTAssertTrue(viewModel.state.meetings.holdsCapture)
    }

    // MARK: - What Stop calls

    func testStopCallsStopNotesAndClosesTheBand() async throws {
        let state = capturing()
        state.toggleMeetingStop()
        XCTAssertEqual(state.notchBand, .meetingStop)

        state.stopMeetingFromNotch()
        XCTAssertNil(state.meetingStopAt)
        XCTAssertFalse(state.meetings.isRecording, "`stopNotes()` cleared the session")
        XCTAssertTrue(state.meetings.holdsCapture, "the capture is still closing, and the notch still shows it")
        XCTAssertNotEqual(state.notchBand, .meetingStop)

        for _ in 0..<500 where state.meetings.holdsCapture { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(state.meetings.holdsCapture)
        XCTAssertEqual(state.meetings.captureClosing, 0)
    }

    func testAStopWithNoCaptureDoesNothing() {
        let state = AppState()
        state.meetings.seedStateForTesting(state)
        state.meetingStopAt = AppClock.now
        state.stopMeetingFromNotch()
        XCTAssertNil(state.meetingStopAt)
        XCTAssertFalse(state.meetings.holdsCapture)
    }
}
