import XCTest
@testable import WhisperMaster

/// The Snooze capsule on the due-reminder banner. The banner is one band, so its capsule is
/// clickable by the same two predicates as its checkbox: `DictationPillContent.allowsHitTesting`
/// (`showDueReminder`) and the window's `setInteractive`. Both read
/// `AppState.shouldShowDueReminderBanner`, which is what this test pins.
@MainActor
final class DueReminderSnoozeTests: XCTestCase {
    private func state(due reminder: ReminderItem) -> AppState {
        let state = AppState()
        state.notesStore.persistenceEnabled = false
        state.notesStore.upsertReminder(reminder)
        state.dueReminder = reminder
        state.dueReminderAt = AppClock.now
        return state
    }

    func testSnoozePushesTheReminderOutAndClosesTheBand() {
        let reminder = ReminderItem(title: "Call Migner", dueDate: Date().addingTimeInterval(-30))
        let state = state(due: reminder)
        XCTAssertTrue(state.shouldShowDueReminderBanner, "the band is up, so its controls take clicks")

        state.snoozeDueReminder()

        let stored = state.notesStore.reminders.first { $0.id == reminder.id }
        let delay = stored?.dueDate.timeIntervalSinceNow ?? 0
        XCTAssertEqual(delay, AppState.dueReminderSnooze, accuracy: 5)
        XCTAssertNil(stored?.firedAt, "it fires again when it comes due")
        XCTAssertEqual(stored?.isCompleted, false)
        XCTAssertNil(state.dueReminder)
        XCTAssertFalse(state.shouldShowDueReminderBanner)
    }

    func testTheCapsuleSaysTenMinutes() {
        XCTAssertEqual(AppState.dueReminderSnooze, 600)
        XCTAssertEqual(NowPhrase.relative(AppState.dueReminderSnooze), "10m")
    }

    func testSnoozeWithNoBandDoesNothing() {
        let state = AppState()
        state.notesStore.persistenceEnabled = false
        state.snoozeDueReminder()
        XCTAssertNil(state.dueReminder)
    }
}
