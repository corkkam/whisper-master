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

    /// The ladder ranks the snoozed reminder again at once. It is now due in 10 minutes, which is
    /// inside `reminderHorizon`, so rung 4 names it ("in 10m") until it fires again. That is the
    /// ladder working. A snoozed-until field would be needed to hold it back, so this pins the
    /// present rule, and a change to it is a choice.
    func testAfterASnoozeTheNotchNamesTheReminderAsDueSoon() {
        let reminder = ReminderItem(title: "Call Migner", dueDate: AppClock.now.addingTimeInterval(-30))
        let state = state(due: reminder)
        state.now.recompute()
        XCTAssertEqual(state.now.item?.kind, .reminderOverdue, "before: late")

        state.snoozeDueReminder()

        let item = state.now.item
        XCTAssertEqual(item?.kind, .reminderSoon)
        XCTAssertEqual(item?.reminderID, reminder.id)
        XCTAssertEqual(item.map { NowPhrase.moment(for: $0, now: AppClock.now) }, "in 10m")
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
