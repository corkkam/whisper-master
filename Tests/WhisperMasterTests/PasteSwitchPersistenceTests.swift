import XCTest
@testable import WhisperMaster

/// Auto-paste and sound survive a relaunch. An absent key reads as on. `hidePillWhenIdle` stays
/// transient: a launch always starts it at its default.
@MainActor
final class PasteSwitchPersistenceTests: XCTestCase {
    private let keys = [AppState.autoPasteDefaultsKey, AppState.soundDefaultsKey]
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
