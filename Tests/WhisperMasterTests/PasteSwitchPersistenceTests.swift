import XCTest
@testable import WhisperMaster

/// Auto-paste, sound and the two Notch switches (the day row and the hover panel) survive a
/// relaunch. An absent key reads as on. `hidePillWhenIdle` stays transient: a launch always starts
/// it at its default.
@MainActor
final class PasteSwitchPersistenceTests: XCTestCase {
    private let keys = [
        AppState.autoPasteDefaultsKey, AppState.soundDefaultsKey,
        AppState.nowSurfaceDefaultsKey, AppState.quickActionsDefaultsKey,
    ]
    private var saved: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        saved = Dictionary(uniqueKeysWithValues: keys.compactMap { key in
            UserDefaults.standard.object(forKey: key).map { (key, $0) }
        })
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    override func tearDown() {
        for key in keys {
            if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        super.tearDown()
    }

    func testAbsentKeysReadAsOn() {
        let state = AppState()
        XCTAssertTrue(state.autoPasteEnabled)
        XCTAssertTrue(state.soundEnabled)
        XCTAssertTrue(state.nowSurfaceEnabled)
        XCTAssertTrue(state.quickActionsEnabled)
    }

    /// The Settings group binds to these two, and the keys are the ones that shipped before the
    /// switches did, so nobody who set them by hand loses the choice.
    func testTheNotchSwitchesComeBackAfterARelaunch() {
        let state = AppState()
        state.nowSurfaceEnabled = false
        state.quickActionsEnabled = false
        XCTAssertEqual(UserDefaults.standard.object(forKey: "WhisperMaster.nowSurface.v1") as? Bool, false)
        XCTAssertEqual(UserDefaults.standard.object(forKey: "WhisperMaster.quickActions.v1") as? Bool, false)

        let relaunched = AppState()
        XCTAssertFalse(relaunched.nowSurfaceEnabled)
        XCTAssertFalse(relaunched.quickActionsEnabled)
        relaunched.nowSurfaceEnabled = true
        XCTAssertTrue(AppState().nowSurfaceEnabled)
        XCTAssertFalse(AppState().quickActionsEnabled, "each switch keeps its own key")
    }

    func testBothSwitchesComeBackAfterARelaunch() {
        let state = AppState()
        state.autoPasteEnabled = false
        state.soundEnabled = false
        XCTAssertEqual(UserDefaults.standard.object(forKey: AppState.autoPasteDefaultsKey) as? Bool, false)
        XCTAssertEqual(UserDefaults.standard.object(forKey: AppState.soundDefaultsKey) as? Bool, false)

        let relaunched = AppState()
        XCTAssertFalse(relaunched.autoPasteEnabled)
        XCTAssertFalse(relaunched.soundEnabled)

        relaunched.autoPasteEnabled = true
        XCTAssertTrue(AppState().autoPasteEnabled, "turning it back on persists too")
    }

    func testThePillSwitchIsNotPersisted() {
        let state = AppState()
        state.hidePillWhenIdle = false
        XCTAssertTrue(AppState().hidePillWhenIdle)
    }
}
