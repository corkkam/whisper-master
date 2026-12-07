import XCTest

@testable import WhisperMaster

/// `requestEnd`, `cancelSession` and the hotkey handlers while a recording is still
/// starting. The start Task itself needs the engine and a microphone, so its drop (the
/// cancel, the teardown, no sound) is a manual test: see "Not covered by a test" in
/// `Audio/CLAUDE.md`.
@MainActor
final class SessionEndTests: XCTestCase {
    private final class Counter { var resets = 0 }

    private func viewModel(_ phase: RecordingPhase) -> (DictationViewModel, Counter) {
        let viewModel = DictationViewModel()
        let counter = Counter()
        viewModel.hotkeyGestureReset = { counter.resets += 1 }
        viewModel.state.phase = phase
        return (viewModel, counter)
    }

    // MARK: requestEnd

    func testAnEndWhilePreparingIsKeptAndTheSessionStaysTheTasks() {
        let (viewModel, counter) = viewModel(.preparingModels)
        viewModel.requestEnd()
        XCTAssertTrue(viewModel.sessionIntent.endRequested)
        XCTAssertEqual(viewModel.state.phase, .preparingModels, "only the Task ends the phase")
        XCTAssertEqual(counter.resets, 0)
    }

    func testEveryEndEntryReachesThePreparingSession() {
        let (stop, _) = viewModel(.preparingModels)
        stop.handleHotkeyStop()
        XCTAssertTrue(stop.sessionIntent.endRequested)

        let (toggle, _) = viewModel(.preparingModels)
        toggle.handleHotkeyToggle()
        XCTAssertTrue(toggle.sessionIntent.endRequested)
    }

    func testAnEndWithNothingToEndChangesNothing() {
        for phase: RecordingPhase in [.idle, .stopping, .failed("x")] {
            let (viewModel, counter) = viewModel(phase)
            viewModel.requestEnd()
            XCTAssertFalse(viewModel.sessionIntent.endRequested)
            XCTAssertEqual(viewModel.state.phase, phase)
            XCTAssertEqual(counter.resets, 0)
        }
    }

    // MARK: A press while it starts

    func testANewPressAfterAnEndOwnsTheSession() {
        let (viewModel, _) = viewModel(.preparingModels)
        viewModel.handleHotkeyHandsFree()
        viewModel.requestEnd()
        viewModel.handleHotkeyStart()
        XCTAssertFalse(viewModel.sessionIntent.endRequested)
        XCTAssertFalse(viewModel.sessionIntent.handsFreeRequested, "the new hold starts clean")
        XCTAssertEqual(viewModel.state.phase, .preparingModels, "no second start")
    }

    func testAPressWithNoEndInBetweenKeepsWhatWasAsked() {
        let (viewModel, _) = viewModel(.preparingModels)
        viewModel.handleHotkeyHandsFree()
        viewModel.handleHotkeyStart()
        XCTAssertTrue(viewModel.sessionIntent.handsFreeRequested)
    }

    func testTogglingTwiceWhilePreparingEndsThenKeeps() {
        let (viewModel, _) = viewModel(.preparingModels)
        viewModel.handleHotkeyToggle()
        XCTAssertTrue(viewModel.sessionIntent.endRequested)
        viewModel.handleHotkeyToggle()
        XCTAssertFalse(viewModel.sessionIntent.endRequested, "the third tap is a start again")
    }

    // MARK: Hands-free

    func testALatchWhilePreparingIsKeptAndTheGestureIsNotReset() {
        let (viewModel, counter) = viewModel(.preparingModels)
        viewModel.handleHotkeyHandsFree()
        XCTAssertTrue(viewModel.sessionIntent.handsFreeRequested)
        XCTAssertFalse(viewModel.state.handsFreeActive, "applied when the recording begins")
        XCTAssertEqual(counter.resets, 0)
    }

    func testALatchWithNoSessionResetsTheGesture() {
        let (viewModel, counter) = viewModel(.idle)
        viewModel.handleHotkeyHandsFree()
        XCTAssertFalse(viewModel.sessionIntent.handsFreeRequested)
        XCTAssertEqual(counter.resets, 1)
    }

    func testALatchOnALiveRecordingLatchesAtOnce() {
        let (viewModel, counter) = viewModel(.recording)
        viewModel.handleHotkeyHandsFree()
        XCTAssertTrue(viewModel.state.handsFreeActive)
        XCTAssertEqual(counter.resets, 0)
    }

    // MARK: cancelSession

    func testCancelDoesNothingWhereThereIsNoLiveSession() {
        for phase: RecordingPhase in [.idle, .stopping, .failed("x")] {
            let (viewModel, counter) = viewModel(phase)
            viewModel.state.handsFreeActive = true
            viewModel.cancelSession()
            XCTAssertEqual(viewModel.state.phase, phase)
            XCTAssertTrue(viewModel.state.handsFreeActive, "nothing was torn down")
            XCTAssertFalse(viewModel.sessionIntent.endRequested)
            XCTAssertEqual(counter.resets, 0)
        }
    }

    func testCancelWhilePreparingLeavesTheEngineToTheTask() {
        let (viewModel, counter) = viewModel(.preparingModels)
        viewModel.cancelSession()
        XCTAssertTrue(viewModel.sessionIntent.endRequested)
        XCTAssertEqual(viewModel.state.phase, .preparingModels)
        XCTAssertEqual(counter.resets, 0)
    }

    func testCancelOfALiveRecordingTearsItDown() async throws {
        let (viewModel, counter) = viewModel(.recording)
        viewModel.handleHotkeyHandsFree()
        viewModel.refuseForSignIn("Sign in to use the assistant")
        XCTAssertTrue(viewModel.holdWordsForSignIn)
        XCTAssertTrue(viewModel.state.handsFreeActive)

        viewModel.cancelSession()

        XCTAssertFalse(viewModel.holdWordsForSignIn)
        XCTAssertFalse(viewModel.state.handsFreeActive)
        XCTAssertFalse(viewModel.state.commandCaptureArmed)
        XCTAssertFalse(viewModel.state.agentCaptureArmed)
        XCTAssertEqual(counter.resets, 1, "the latch must not outlive the session")
        for _ in 0..<100 where viewModel.state.phase != .idle {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(viewModel.state.phase, .idle)
    }
}
