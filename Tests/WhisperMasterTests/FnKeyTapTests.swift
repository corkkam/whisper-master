import XCTest
@testable import WhisperMaster

/// The Globe-key tap's pure parts: the swallow decision, the stamp guard that drops a
/// repeat from the second feed, the chord through `handleFlags`, the resync release,
/// and the decision behind undoing an old claim. None of it opens a real tap or
/// reads the keyboard. Whether a swallowed fn press keeps the emoji picker closed is
/// a hardware question these tests cannot answer (not verified on hardware yet).
@MainActor
final class FnKeyTapTests: XCTestCase {
    private let fn: UInt = 0x0080_0000
    private let control: UInt = 0x0004_0000

    // MARK: - Swallow decision

    func testSwallowsOnlyTheFnKeysFlagsChangedWhileFnIsOwned() {
        XCTAssertTrue(FnKeyTap.shouldSwallow(type: .flagsChanged, keyCode: 63, fnIsOwned: true))
        XCTAssertFalse(FnKeyTap.shouldSwallow(type: .flagsChanged, keyCode: 63, fnIsOwned: false),
                       "fn is not a hotkey: macOS keeps its Globe action")
        // Every other modifier key passes in each case.
        for keyCode: UInt16 in [54, 55, 56, 58, 59, 60, 61, 62] {
            XCTAssertFalse(FnKeyTap.shouldSwallow(type: .flagsChanged, keyCode: keyCode, fnIsOwned: true), "\(keyCode)")
            XCTAssertFalse(FnKeyTap.shouldSwallow(type: .flagsChanged, keyCode: keyCode, fnIsOwned: false), "\(keyCode)")
        }
        // Only the modifier-change event, never a key press that carries code 63.
        XCTAssertFalse(FnKeyTap.shouldSwallow(type: .keyDown, keyCode: 63, fnIsOwned: true))
        XCTAssertFalse(FnKeyTap.shouldSwallow(type: .keyUp, keyCode: 63, fnIsOwned: true))
    }

    func testTheSwallowedKeyCodeIsTheFnHotkeysKeyCode() {
        XCTAssertEqual(HotkeyManager.HotkeyOption.fn.keyCode, 63)
    }

    /// `swift test` must not hold a tap: only `AppDelegate.reconcileFnKeyTap` creates one.
    func testNoTapExistsInThisProcess() {
        var count: UInt32 = 0
        XCTAssertEqual(CGGetEventTapList(0, nil, &count), .success)
        var taps = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
        XCTAssertEqual(CGGetEventTapList(count, &taps, &count), .success)
        XCTAssertTrue(taps.prefix(Int(count)).allSatisfy { $0.tappingProcess != getpid() })
    }

    // MARK: - Stamp guard (push-to-talk)

    private func makeHotkey(_ events: @escaping (HotkeyManager.Event) -> Void) -> HotkeyManager {
        HotkeyManager(hotkey: .fn, installMonitors: false, onEvent: events)
    }

    func testALateDuplicatePressAndReleaseDoNotLatchHandsFree() {
        var seen: [HotkeyManager.Event] = []
        let manager = makeHotkey { seen.append($0) }
        // A real hold: down at t=100 (stamp 1), up at t=105 (stamp 2).
        manager.handleFlags(keyCode: 63, flags: fn, now: 100, stamp: 1)
        manager.handleFlags(keyCode: 63, flags: 0, now: 105, stamp: 2)
        // The other feed delivers the same pair late. Without the guard the repeated
        // press reads as a second tap and the app would keep listening.
        manager.handleFlags(keyCode: 63, flags: fn, now: 105.1, stamp: 1)
        manager.handleFlags(keyCode: 63, flags: 0, now: 105.2, stamp: 2)
        XCTAssertEqual(seen, [.start, .stop])
        manager.resetGesture()
    }

    func testAnInOrderDuplicateFromTheSecondFeedAddsNothing() {
        var seen: [HotkeyManager.Event] = []
        let manager = makeHotkey { seen.append($0) }
        manager.handleFlags(keyCode: 63, flags: fn, now: 100, stamp: 1)
        manager.handleFlags(keyCode: 63, flags: fn, now: 100, stamp: 1)
        manager.handleFlags(keyCode: 63, flags: 0, now: 105, stamp: 2)
        manager.handleFlags(keyCode: 63, flags: 0, now: 105, stamp: 2)
        XCTAssertEqual(seen, [.start, .stop])
        manager.resetGesture()
    }

    func testAnotherKeysEventNeverMovesTheStampOrTheKey() {
        var seen: [HotkeyManager.Event] = []
        let manager = makeHotkey { seen.append($0) }
        manager.handleFlags(keyCode: 59, flags: control, now: 99, stamp: 50)  // left control
        manager.handleFlags(keyCode: 63, flags: fn, now: 100, stamp: 1)
        XCTAssertEqual(seen, [.start], "a newer stamp on another key must not hide the fn press")
        manager.handleFlags(keyCode: 63, flags: 0, now: 105, stamp: 2)
        manager.resetGesture()
    }

    // MARK: - Resync release

    func testASynthesizedReleaseStopsAHeldKeyOnceAndASecondIsANoOp() {
        var seen: [HotkeyManager.Event] = []
        let manager = makeHotkey { seen.append($0) }
        manager.handleFlags(keyCode: 63, flags: fn, now: 100, stamp: 1)
        // The release was lost: `resyncFnState` feeds fn-up with no stamp.
        manager.handleFlags(keyCode: 63, flags: 0, now: 105, stamp: nil)
        manager.handleFlags(keyCode: 63, flags: 0, now: 105.5, stamp: nil)
        XCTAssertEqual(seen, [.start, .stop])
        // The real release arriving late is a repeat of the same edge.
        manager.handleFlags(keyCode: 63, flags: 0, now: 106, stamp: 2)
        XCTAssertEqual(seen, [.start, .stop])
        manager.resetGesture()
    }

    func testASynthesizedReleaseReleasesTheChordToo() {
        var seen: [ModifierChordMonitor.Event] = []
        let chord = ModifierChordMonitor(chord: .command, installMonitors: false) { seen.append($0) }
        chord.handleFlags(keyCode: 63, flags: fn, now: 100, stamp: 1)
        chord.handleFlags(keyCode: 59, flags: fn | control, now: 100.1, stamp: 2)
        chord.handleFlags(keyCode: 63, flags: 0, now: 105, stamp: nil)
        chord.handleFlags(keyCode: 63, flags: 0, now: 105.1, stamp: nil)
        XCTAssertEqual(seen, [.engaged, .released])
    }

    // MARK: - The chord through handleFlags

    /// fn arrives from the tap feed (code 63) and control from a monitor (code 59).
    func testTheChordEngagesAndReleasesOnceInEveryPressAndReleaseOrder() {
        enum Step { case fnDown, controlDown, fnUp, controlUp }
        let orders: [[Step]] = [
            [.fnDown, .controlDown, .fnUp, .controlUp],
            [.fnDown, .controlDown, .controlUp, .fnUp],
            [.controlDown, .fnDown, .fnUp, .controlUp],
            [.controlDown, .fnDown, .controlUp, .fnUp],
        ]
        for order in orders {
            var seen: [ModifierChordMonitor.Event] = []
            let chord = ModifierChordMonitor(chord: .command, installMonitors: false) { seen.append($0) }
            var fnHeld = false
            var controlHeld = false
            var stamp: UInt64 = 0
            for step in order {
                stamp += 1
                switch step {
                case .fnDown: fnHeld = true
                case .fnUp: fnHeld = false
                case .controlDown: controlHeld = true
                case .controlUp: controlHeld = false
                }
                let flags = (fnHeld ? fn : 0) | (controlHeld ? control : 0)
                let keyCode: UInt16 = (step == .fnDown || step == .fnUp) ? 63 : 59
                chord.handleFlags(keyCode: keyCode, flags: flags, now: 100 + Double(stamp), stamp: stamp)
            }
            XCTAssertEqual(seen, [.engaged, .released], "\(order)")
        }
    }

    /// One HID report can carry two modifier changes under one timestamp.
    func testTwoChordEventsThatShareOneStampBothCount() {
        var seen: [ModifierChordMonitor.Event] = []
        let chord = ModifierChordMonitor(chord: .command, installMonitors: false) { seen.append($0) }
        chord.handleFlags(keyCode: 63, flags: fn, now: 100, stamp: 5)
        chord.handleFlags(keyCode: 59, flags: fn | control, now: 100, stamp: 5)
        XCTAssertEqual(seen, [.engaged])
    }

    func testAStampOfZeroIsNotDropped() {
        var seen: [HotkeyManager.Event] = []
        let manager = makeHotkey { seen.append($0) }
        manager.handleFlags(keyCode: 63, flags: fn, now: 100, stamp: 0)
        XCTAssertEqual(seen, [.start])
        manager.handleFlags(keyCode: 63, flags: 0, now: 105, stamp: 0)
        manager.resetGesture()
    }

    func testALateOlderEventDoesNotBreakAHeldChord() {
        var seen: [ModifierChordMonitor.Event] = []
        let chord = ModifierChordMonitor(chord: .command, installMonitors: false) { seen.append($0) }
        chord.handleFlags(keyCode: 59, flags: fn | control, now: 100.2, stamp: 5)
        // The fn press (older, and without control in its snapshot) arrives after.
        chord.handleFlags(keyCode: 63, flags: fn, now: 100.1, stamp: 4)
        XCTAssertEqual(seen, [.engaged])
    }

    // MARK: - Undoing an old claim

    func testUndoDeletesTheKeyWhenTheOldValueWasMacOSsDefault() {
        XCTAssertEqual(FnKeyBehavior.restoreStep(claimed: true, previous: .showEmoji, current: .doNothing), .deleteKey)
    }

    func testUndoWritesBackAnotherRecordedValue() {
        XCTAssertEqual(
            FnKeyBehavior.restoreStep(claimed: true, previous: .changeInputSource, current: .doNothing),
            .write(.changeInputSource))
    }

    func testUndoLeavesAValueSomeoneElseSetAndOnlyClearsOurRecord() {
        XCTAssertEqual(FnKeyBehavior.restoreStep(claimed: true, previous: .showEmoji, current: .startDictation), .clearClaimOnly)
        XCTAssertEqual(FnKeyBehavior.restoreStep(claimed: true, previous: .showEmoji, current: nil), .clearClaimOnly)
    }

    func testUndoTouchesNothingWithoutAClaim() {
        XCTAssertEqual(FnKeyBehavior.restoreStep(claimed: false, previous: .showEmoji, current: .doNothing), .nothing)
        XCTAssertEqual(FnKeyBehavior.restoreStep(claimed: false, previous: .showEmoji, current: nil), .nothing)
    }
}
