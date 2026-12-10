import CoreGraphics
import XCTest
@testable import WhisperMaster

/// The Esc rule of the one key tap (`FnKeyTap`): which events it consumes. Pure. No test opens a
/// real tap, and none reads the keyboard. Whether macOS lets the tap see Esc with the
/// Accessibility grant alone, and whether the key's flags carry the push-to-talk bit, are
/// hardware questions (not verified on hardware yet).
@MainActor
final class EscapeCancelTests: XCTestCase {
    private typealias Key = HotkeyManager.HotkeyOption
    private let esc = EscapeCancel.keyCode

    /// A rule that the main actor has armed for `key`.
    private func armed(_ key: Key = .fn) -> EscapeCancel {
        EscapeCancel(armed: true, modifierBit: key.modifierBit)
    }

    // MARK: - The consume decision

    func testEscIsKeyCode53() {
        XCTAssertEqual(EscapeCancel.keyCode, 53)
    }

    func testCancelsOnlyOnTheEscKeyDownWhileArmedAndTheKeyIsHeld() {
        var rule = armed()
        XCTAssertEqual(
            rule.decide(type: .keyDown, keyCode: esc, flags: Key.fn.modifierBit, isRepeat: false), .cancel)
    }

    func testPassesWhenTheMainActorHasNotArmedIt() {
        // Idle, preparing, hands-free, toggle mode and a released key all leave the flag false.
        var rule = EscapeCancel(armed: false, modifierBit: Key.fn.modifierBit)
        XCTAssertEqual(
            rule.decide(type: .keyDown, keyCode: esc, flags: Key.fn.modifierBit, isRepeat: false), .pass)
        XCTAssertEqual(rule.decide(type: .keyUp, keyCode: esc, flags: Key.fn.modifierBit, isRepeat: false), .pass)
    }

    /// The flag can lag a key release by a tick. The event's own flags are the check at the instant.
    func testPassesWhenTheEventLacksThePushToTalkBit() {
        var rule = armed()
        XCTAssertEqual(rule.decide(type: .keyDown, keyCode: esc, flags: 0, isRepeat: false), .pass)
        XCTAssertTrue(rule.armed, "a pass leaves the flag to the main actor")
        let control: UInt = 0x0004_0000
        XCTAssertEqual(rule.decide(type: .keyDown, keyCode: esc, flags: control, isRepeat: false), .pass)
    }

    func testEachPushToTalkKeyNeedsItsOwnBit() {
        for key in Key.allCases {
            var own = armed(key)
            XCTAssertEqual(
                own.decide(type: .keyDown, keyCode: esc, flags: key.modifierBit, isRepeat: false), .cancel,
                "\(key)")
            for other in Key.allCases where other != key {
                var wrong = armed(key)
                XCTAssertEqual(
                    wrong.decide(type: .keyDown, keyCode: esc, flags: other.modifierBit, isRepeat: false), .pass,
                    "\(key) armed, \(other) held")
            }
        }
    }

    func testABitThatIsNotSetNeverCancels() {
        var rule = EscapeCancel(armed: true, modifierBit: 0)
        XCTAssertEqual(rule.decide(type: .keyDown, keyCode: esc, flags: 0, isRepeat: false), .pass)
        XCTAssertEqual(rule.decide(type: .keyDown, keyCode: esc, flags: .max, isRepeat: false), .pass)
    }

    func testEveryOtherKeyPassesUnchanged() {
        for keyCode in UInt16(0)...127 where keyCode != esc {
            for type in [CGEventType.keyDown, .keyUp] {
                var rule = armed()
                XCTAssertEqual(
                    rule.decide(type: type, keyCode: keyCode, flags: Key.fn.modifierBit, isRepeat: false), .pass,
                    "key \(keyCode)")
                XCTAssertEqual(
                    rule.decide(type: type, keyCode: keyCode, flags: Key.fn.modifierBit, isRepeat: true), .pass,
                    "key \(keyCode) repeat")
                XCTAssertTrue(rule.armed)
            }
        }
        var rule = armed()
        XCTAssertEqual(
            rule.decide(type: .flagsChanged, keyCode: esc, flags: Key.fn.modifierBit, isRepeat: false), .pass)
    }

    // MARK: - The press that cancelled

    func testTheRepeatsAndTheKeyUpOfTheCancellingPressAreConsumed() {
        var rule = armed()
        XCTAssertEqual(rule.decide(type: .keyDown, keyCode: esc, flags: Key.fn.modifierBit, isRepeat: false), .cancel)
        XCTAssertFalse(rule.armed, "one press cancels once, before the main actor has run")
        for _ in 0..<5 {
            XCTAssertEqual(
                rule.decide(type: .keyDown, keyCode: esc, flags: Key.fn.modifierBit, isRepeat: true), .consume)
        }
        // The person let go of the push-to-talk key first: the key-up carries no bit.
        XCTAssertEqual(rule.decide(type: .keyUp, keyCode: esc, flags: 0, isRepeat: false), .consume)
        XCTAssertEqual(rule.decide(type: .keyUp, keyCode: esc, flags: 0, isRepeat: false), .pass,
                       "only the one key-up is ours")
    }

    func testARepeatOrAKeyUpWithNoCancelPasses() {
        // Esc was down before the key was: its repeats and its key-up belong to the front app.
        var rule = armed()
        XCTAssertEqual(rule.decide(type: .keyDown, keyCode: esc, flags: Key.fn.modifierBit, isRepeat: true), .pass)
        XCTAssertEqual(rule.decide(type: .keyUp, keyCode: esc, flags: Key.fn.modifierBit, isRepeat: false), .pass)
        XCTAssertTrue(rule.armed)
    }

    func testTheNextEscPressAfterTheCancelPassesUntilTheMainActorArmsAgain() {
        var rule = armed()
        _ = rule.decide(type: .keyDown, keyCode: esc, flags: Key.fn.modifierBit, isRepeat: false)
        XCTAssertEqual(rule.decide(type: .keyUp, keyCode: esc, flags: Key.fn.modifierBit, isRepeat: false), .consume)
        XCTAssertEqual(
            rule.decide(type: .keyDown, keyCode: esc, flags: Key.fn.modifierBit, isRepeat: false), .pass,
            "the phase is idle by now: Esc is the front app's")
    }

    /// A key-up that never arrived (the tap was off for a moment) must not eat the next press's.
    func testALostKeyUpDoesNotEatTheNextPressesKeyUp() {
        var rule = armed()
        _ = rule.decide(type: .keyDown, keyCode: esc, flags: Key.fn.modifierBit, isRepeat: false)
        rule.pressIsDown = false  // what the tap does when macOS disables it and it enables itself again
        XCTAssertEqual(rule.decide(type: .keyUp, keyCode: esc, flags: 0, isRepeat: false), .pass)
        var later = EscapeCancel(armed: false, modifierBit: Key.fn.modifierBit, pressIsDown: true)
        XCTAssertEqual(
            later.decide(type: .keyDown, keyCode: esc, flags: 0, isRepeat: false), .pass,
            "a fresh press that passes ends the old one")
        XCTAssertEqual(later.decide(type: .keyUp, keyCode: esc, flags: 0, isRepeat: false), .pass)
    }

    // MARK: - What arms it

    func testItIsArmedOnlyWhileRecordingWithTheKeyHeldAndNoLatch() {
        let phases: [RecordingPhase] = [.idle, .preparingModels, .recording, .stopping, .failed("x")]
        for phase in phases {
            for keyDown in [false, true] {
                for handsFree in [false, true] {
                    for holdToTalk in [false, true] {
                        let want = phase == .recording && keyDown && !handsFree && holdToTalk
                        XCTAssertEqual(
                            EscapeCancel.armed(phase: phase, keyDown: keyDown, handsFree: handsFree, holdToTalk: holdToTalk),
                            want, "\(phase) down \(keyDown) latch \(handsFree) hold \(holdToTalk)")
                    }
                }
            }
        }
    }

    /// The flag follows the state at once. A tick that came 0.5 s late would miss an Esc pressed
    /// right after the recording began, and would consume one pressed after it ended.
    func testTheStateTellsTheOwnerWhenAFlagInputChanges() {
        let state = AppState()
        var calls = 0
        state.captureInputsChanged = { calls += 1 }
        state.phase = .recording
        XCTAssertEqual(calls, 1)
        state.phase = .recording
        XCTAssertEqual(calls, 1, "the same phase is not a change")
        state.handsFreeActive = true
        XCTAssertEqual(calls, 2)
        state.handsFreeActive = true
        XCTAssertEqual(calls, 2)
        state.phase = .idle
        XCTAssertEqual(calls, 3)
        state.captureInputsChanged = nil
    }

    // MARK: - One tap

    func testTheOneTapListensToFlagsAndKeysAndNothingElse() {
        let mask = FnKeyTap.eventMask
        let wanted: [CGEventType] = [.flagsChanged, .keyDown, .keyUp]
        for type in wanted {
            XCTAssertNotEqual(mask & (CGEventMask(1) << type.rawValue), 0, "\(type)")
        }
        let expected = wanted.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        XCTAssertEqual(mask, expected, "no mouse, scroll or tablet event")
    }

    /// The swallow decision for fn is unchanged by the key mask: a key event that carries code 63
    /// is never swallowed.
    func testTheFnSwallowRuleStillTakesOnlyFlagsChanged() {
        XCTAssertFalse(FnKeyTap.shouldSwallow(type: .keyDown, keyCode: 63, fnIsOwned: true))
        XCTAssertTrue(FnKeyTap.shouldSwallow(type: .flagsChanged, keyCode: 63, fnIsOwned: true))
    }
}
