import XCTest

@testable import WhisperMaster

/// The pure half of "let go while it was still starting": what the press asked for and
/// how long it had been down. The view model's use of it is in `SessionEndTests`.
final class SessionIntentTests: XCTestCase {
    func testAFreshIntentAsksForNothing() {
        let intent = SessionIntent(pressedAt: 10)
        XCTAssertFalse(intent.endRequested)
        XCTAssertFalse(intent.handsFreeRequested)
        XCTAssertFalse(intent.droppedAfterDeliberateHold)
    }

    func testTheDefaultPressTimeIsNow() {
        let before = ProcessInfo.processInfo.systemUptime
        let intent = SessionIntent()
        XCTAssertGreaterThanOrEqual(intent.pressedAt, before)
        XCTAssertLessThanOrEqual(intent.pressedAt, ProcessInfo.processInfo.systemUptime)
    }

    func testAnEndIsRecordedWithTheHoldItEnded() {
        var intent = SessionIntent(pressedAt: 10)
        intent.requestEnd(at: 10.2)
        XCTAssertTrue(intent.endRequested)
        XCTAssertEqual(intent.heldAtEnd, 0.2, accuracy: 0.0001)
    }

    func testAShortHoldStaysSilent() {
        var intent = SessionIntent(pressedAt: 10)
        intent.requestEnd(at: 10.34)
        XCTAssertFalse(intent.droppedAfterDeliberateHold)
    }

    func testAHoldOfTheTapLimitOrMoreIsWorthAWord() {
        // From zero, so the subtraction is exact and the limit itself is what is tested.
        var exact = SessionIntent(pressedAt: 0)
        exact.requestEnd(at: SessionIntent.deliberateHold)
        XCTAssertTrue(exact.droppedAfterDeliberateHold)

        var long = SessionIntent(pressedAt: 10)
        long.requestEnd(at: 12)
        XCTAssertTrue(long.droppedAfterDeliberateHold)
    }

    func testTheLimitMatchesTheGestureRecognisersTapLimit() {
        XCTAssertEqual(SessionIntent.deliberateHold, HotkeyGesture().tapMaxHold)
    }

    /// The Task may notice the end behind a slow engine, seconds later. The second
    /// request, and the time it is noticed, must not stretch a short hold.
    func testTheFirstEndWins() {
        var intent = SessionIntent(pressedAt: 10)
        intent.requestEnd(at: 10.1)
        intent.requestEnd(at: 15)
        XCTAssertEqual(intent.heldAtEnd, 0.1, accuracy: 0.0001)
        XCTAssertFalse(intent.droppedAfterDeliberateHold)
    }

    func testAClockStepBackwardsIsNotANegativeHold() {
        var intent = SessionIntent(pressedAt: 10)
        intent.requestEnd(at: 9)
        XCTAssertEqual(intent.heldAtEnd, 0)
    }

    func testHandsFreeIsIndependentOfTheEnd() {
        var intent = SessionIntent(pressedAt: 10)
        intent.handsFreeRequested = true
        XCTAssertFalse(intent.endRequested)
        intent.requestEnd(at: 10.1)
        XCTAssertTrue(intent.handsFreeRequested)
    }

    /// A new hold is a new intent: nothing of the dropped one carries over.
    func testANewIntentForgetsTheLastOne() {
        var old = SessionIntent(pressedAt: 10)
        old.handsFreeRequested = true
        old.requestEnd(at: 11)
        let new = SessionIntent(pressedAt: 12)
        XCTAssertFalse(new.endRequested)
        XCTAssertFalse(new.handsFreeRequested)
        XCTAssertNotEqual(new, old)
    }
}
