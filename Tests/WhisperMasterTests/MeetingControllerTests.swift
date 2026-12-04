import XCTest
@testable import WhisperMaster

/// `holdsCapture` is what the notch and the tray read. It stays true from the moment
/// a session exists until `MeetingSession.stop` has returned, so there is no frame
/// where a capture is open and nothing says so.
@MainActor
final class MeetingControllerTests: XCTestCase {
    private func controller() -> (MeetingController, AppState) {
        let state = AppState()
        state.notesStore.persistenceEnabled = false
        state.meetings.seedStateForTesting(state)
        state.meetings.seedSessionForSnapshot(
            MeetingSession(
                call: DetectedCall(name: "Google Meet", bundleFamily: "com.google.Chrome",
                                   calendarTitle: "Weekly sync")))
        return (state.meetings, state)
    }

    func testNothingIsHeldBeforeASessionExists() {
        let state = AppState()
        XCTAssertFalse(state.meetings.holdsCapture)
        XCTAssertNil(state.meetings.captureStartedAt)
    }

    func testASessionIsHeld() {
        let (meetings, _) = controller()
        XCTAssertTrue(meetings.holdsCapture)
        XCTAssertNotNil(meetings.captureStartedAt)
    }

    func testTheCaptureIsHeldWhileItClosesAndNotAfter() async throws {
        // `MeetingController` holds its `AppState` weakly, so the test keeps it.
        let (meetings, state) = controller()
        defer { withExtendedLifetime(state) {} }
        let started = try XCTUnwrap(meetings.captureStartedAt)
        let task = try XCTUnwrap(meetings.stopNotes())
        // The same step that cleared `session` raised the closing count.
        XCTAssertFalse(meetings.isRecording)
        XCTAssertTrue(meetings.holdsCapture, "no frame where neither holds")
        XCTAssertEqual(meetings.captureStartedAt, started, "the minutes keep counting")
        await task.value
        XCTAssertFalse(meetings.holdsCapture)
        XCTAssertNil(meetings.captureStartedAt)
        XCTAssertEqual(meetings.captureClosing, 0)
    }

    func testAStopWithNoSessionHoldsNothing() {
        let state = AppState()
        state.meetings.seedStateForTesting(state)
        XCTAssertNil(state.meetings.stopNotes())
        XCTAssertFalse(state.meetings.holdsCapture)
        XCTAssertEqual(state.meetings.captureClosing, 0)
    }
}
