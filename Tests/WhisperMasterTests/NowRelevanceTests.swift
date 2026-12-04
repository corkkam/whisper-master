import XCTest

@testable import WhisperMaster

/// The ambient notch row's relevance ladder. Pure and clock-injected, so the
/// horizons are pinned here rather than discovered by waiting for a meeting.
final class NowRelevanceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_770_000_000)

    private func event(_ title: String,
                       startsIn offset: TimeInterval,
                       lasting duration: TimeInterval = 1800,
                       allDay: Bool = false,
                       join: String? = nil) -> DayEvent {
        DayEvent(
            id: title, title: title,
            start: now.addingTimeInterval(offset),
            end: now.addingTimeInterval(offset + duration),
            isAllDay: allDay,
            calendarTitle: "Work", sourceTitle: "Google",
            instanceLabel: "Work",
            joinURL: join.flatMap(URL.init(string:)))
    }

    private func reminder(_ title: String,
                          dueIn offset: TimeInterval,
                          completed: Bool = false) -> ReminderItem {
        ReminderItem(
            title: title, dueDate: now.addingTimeInterval(offset), isCompleted: completed)
    }

    // MARK: - The ordering

    func testNothingInsideAHorizonLeavesTheNotchDark() {
        let item = NowRelevance.pick(
            events: [event("Retro", startsIn: 5 * 3600)],
            reminders: [reminder("Later", dueIn: 4 * 3600)],
            now: now)
        XCTAssertNil(item)
    }

    func testAMeetingInProgressOutranksEverything() {
        let item = NowRelevance.pick(
            events: [event("Standup", startsIn: -240), event("Review", startsIn: 120)],
            reminders: [reminder("Late thing", dueIn: -600)],
            now: now)
        XCTAssertEqual(item?.title, "Standup")
        XCTAssertEqual(item?.kind, .meetingNow)
    }

    func testTheMostRecentlyStartedMeetingWins() {
        // A short standup inside a long focus block is the one you are in.
        let item = NowRelevance.pick(
            events: [
                event("Focus", startsIn: -240, lasting: 7200),
                event("Standup", startsIn: -60, lasting: 900),
            ],
            reminders: [], now: now)
        XCTAssertEqual(item?.title, "Standup")
    }

    func testAnImminentMeetingOutranksAnOverdueReminder() {
        let item = NowRelevance.pick(
            events: [event("Review", startsIn: 5 * 60)],
            reminders: [reminder("Rotate the key", dueIn: -3600)],
            now: now)
        XCTAssertEqual(item?.kind, .meetingSoon)
    }

    func testAnOverdueReminderIsShownWhileAnEventIsFarOff() {
        let item = NowRelevance.pick(
            events: [event("Review", startsIn: 40 * 60)],
            reminders: [reminder("Rotate the key", dueIn: -60)],
            now: now)
        XCTAssertEqual(item?.kind, .reminderOverdue)
        XCTAssertEqual(item?.title, "Rotate the key")
    }

    func testTheOldestOverdueReminderInsideTheHourIsTheOneShown() {
        let item = NowRelevance.pick(
            events: [],
            reminders: [reminder("Twenty minutes ago", dueIn: -20 * 60), reminder("Fifty minutes ago", dueIn: -50 * 60)],
            now: now)
        XCTAssertEqual(item?.title, "Fifty minutes ago")
    }

    // MARK: - Horizons

    func testAMeetingJustOutsideItsHorizonLeavesTheNotchDark() {
        // There is no look-ahead rung: past ten minutes it is not news.
        let item = NowRelevance.pick(
            events: [event("Review", startsIn: NowRelevance.meetingHorizon + 60)],
            reminders: [], now: now)
        XCTAssertNil(item)
    }

    func testARunningMeetingKeepsTheBezelForFiveMinutesOnly() {
        func pick(startedAgo seconds: TimeInterval) -> NowItem? {
            NowRelevance.pick(
                events: [event("Standup", startsIn: -seconds, lasting: 3600)], reminders: [], now: now)
        }
        XCTAssertEqual(pick(startedAgo: NowRelevance.runningWindow - 1)?.kind, .meetingNow)
        XCTAssertNil(pick(startedAgo: NowRelevance.runningWindow), "the window is the first five minutes")
        XCTAssertNil(pick(startedAgo: 20 * 60))
    }

    func testAMeetingPastItsWindowGivesWayToTheNextThing() {
        let item = NowRelevance.pick(
            events: [event("Standup", startsIn: -20 * 60, lasting: 3600), event("Review", startsIn: 5 * 60)],
            reminders: [], now: now)
        XCTAssertEqual(item?.title, "Review")
    }

    func testAnOverdueReminderKeepsTheBezelForAnHourOnly() {
        func pick(lateBy seconds: TimeInterval) -> NowItem? {
            NowRelevance.pick(events: [], reminders: [reminder("Rotate", dueIn: -seconds)], now: now)
        }
        XCTAssertEqual(pick(lateBy: NowRelevance.overdueWindow)?.kind, .reminderOverdue)
        XCTAssertNil(pick(lateBy: NowRelevance.overdueWindow + 1))
    }

    /// The window is applied before the oldest is taken. Otherwise last night's reminder would
    /// hide the one from ten minutes ago, and then itself fall out of the window.
    func testTheWindowIsAppliedBeforeTheOldestIsTaken() {
        let item = NowRelevance.pick(
            events: [],
            reminders: [reminder("Three hours late", dueIn: -3 * 3600), reminder("Ten minutes late", dueIn: -600)],
            now: now)
        XCTAssertEqual(item?.title, "Ten minutes late")
    }

    // MARK: - While a capture holds the leading wing

    func testARunningMeetingIsSkippedWhileACaptureHoldsTheWing() {
        let events = [event("Standup", startsIn: -120), event("Review", startsIn: 5 * 60)]
        XCTAssertEqual(NowRelevance.pick(events: events, reminders: [], now: now)?.title, "Standup")
        XCTAssertEqual(
            NowRelevance.pick(events: events, reminders: [], now: now, skipRunning: true)?.title,
            "Review", "the next rung rides beside the recording dot")
        XCTAssertNil(
            NowRelevance.pick(
                events: [event("Standup", startsIn: -120)], reminders: [], now: now, skipRunning: true),
            "with nothing else, the dot stands alone")
    }

    // MARK: - Join hides the event

    func testAnEventWhoseJoinWasClickedIsOutForItsOccurrence() {
        let review = event("Review", startsIn: 5 * 60)
        let hidden: Set<NowEventKey> = [NowEventKey(review)]
        XCTAssertNil(NowRelevance.pick(events: [review], reminders: [], now: now, hidden: hidden))
        XCTAssertEqual(
            NowRelevance.pick(
                events: [review], reminders: [reminder("Rotate", dueIn: -600)], now: now, hidden: hidden)?.kind,
            .reminderOverdue, "the ladder carries on to the next rung")
    }

    func testAJoinOnOneDayOfARepeatingEventDoesNotHideTheNextDay() {
        // A repeating event shares its id on every day: the key is the id and the start.
        let today = DayEvent(
            id: "weekly", title: "Weekly sync", start: now.addingTimeInterval(300),
            end: now.addingTimeInterval(1800), isAllDay: false, calendarTitle: "Work",
            sourceTitle: "Google", instanceLabel: "Work")
        let tomorrow = DayEvent(
            id: "weekly", title: "Weekly sync", start: now.addingTimeInterval(86400 + 300),
            end: now.addingTimeInterval(86400 + 1800), isAllDay: false, calendarTitle: "Work",
            sourceTitle: "Google", instanceLabel: "Work")
        XCTAssertNotEqual(NowEventKey(today), NowEventKey(tomorrow))
        let hidden: Set<NowEventKey> = [NowEventKey(today)]
        XCTAssertNil(NowRelevance.pick(events: [today], reminders: [], now: now, hidden: hidden))
        let nextDay = now.addingTimeInterval(86400)
        XCTAssertEqual(
            NowRelevance.pick(events: [tomorrow], reminders: [], now: nextDay.addingTimeInterval(-60), hidden: hidden)?.title,
            "Weekly sync")
    }

    func testAReminderInsideItsHorizonIsShown() {
        let item = NowRelevance.pick(
            events: [],
            reminders: [reminder("Ship it", dueIn: NowRelevance.reminderHorizon - 60)],
            now: now)
        XCTAssertEqual(item?.kind, .reminderSoon)
    }

    // MARK: - Exclusions

    func testAnAllDayEventNeverBecomesTheAmbientItem() {
        // It has no moment to count down to, so "in 6m" would be a lie about
        // something that is true for sixteen hours.
        let item = NowRelevance.pick(
            events: [event("Company offsite", startsIn: -3600, lasting: 86400, allDay: true)],
            reminders: [], now: now)
        XCTAssertNil(item)
    }

    func testACompletedReminderIsNotShown() {
        let item = NowRelevance.pick(
            events: [],
            reminders: [reminder("Done already", dueIn: -600, completed: true)],
            now: now)
        XCTAssertNil(item)
    }

    // MARK: - What the item carries

    func testAMeetingCarriesItsJoinLinkAndAReminderCarriesItsID() {
        let meeting = NowRelevance.pick(
            events: [event("Review", startsIn: 120, join: "https://acme.zoom.us/j/1")],
            reminders: [], now: now)
        XCTAssertEqual(meeting?.joinURL?.absoluteString, "https://acme.zoom.us/j/1")
        XCTAssertNil(meeting?.reminderID)

        let due = reminder("Rotate the key", dueIn: -60)
        let late = NowRelevance.pick(events: [], reminders: [due], now: now)
        XCTAssertEqual(late?.reminderID, due.id)
        XCTAssertNil(late?.joinURL)
    }

    // MARK: - Wording

    func testTheCountdownIsWholeMinutesRoundedUp() {
        // Rounded up, so a meeting thirty seconds away is never "in 0m".
        XCTAssertEqual(NowPhrase.relative(30), "1m")
        XCTAssertEqual(NowPhrase.relative(6 * 60), "6m")
        XCTAssertEqual(NowPhrase.relative(6 * 60 + 1), "7m")
    }

    func testPastNinetyMinutesTheCountdownSwitchesToHours() {
        XCTAssertEqual(NowPhrase.relative(90 * 60), "90m")
        XCTAssertEqual(NowPhrase.relative(118 * 60), "2h")
    }

    func testAMeetingInProgressSaysNowAndALateReminderSaysOverdue() {
        let running = NowRelevance.pick(
            events: [event("Standup", startsIn: -120)], reminders: [], now: now)
        XCTAssertEqual(NowPhrase.moment(for: running!, now: now), "now")

        let late = NowRelevance.pick(
            events: [], reminders: [reminder("Rotate", dueIn: -600)], now: now)
        XCTAssertEqual(NowPhrase.moment(for: late!, now: now), "overdue")
    }

    /// The band is measured against this string, so it has to cover everything the
    /// row actually draws — the marker, and the Join pill when there is one.
    func testTheSizingLabelChargesMoreWhenThereIsAJoinPill() {
        let plain = NowRelevance.pick(
            events: [event("Review", startsIn: 120)], reminders: [], now: now)!
        let joinable = NowRelevance.pick(
            events: [event("Review", startsIn: 120, join: "https://acme.zoom.us/j/1")],
            reminders: [], now: now)!
        XCTAssertGreaterThan(
            NotchNowRow.sizingLabel(joinable, now: now).count,
            NotchNowRow.sizingLabel(plain, now: now).count)
    }

    /// A reminder never offers Join, whatever else the row carries.
    func testAReminderIsNeverJoinable() {
        let late = NowRelevance.pick(
            events: [], reminders: [reminder("Rotate", dueIn: -600)], now: now)!
        XCTAssertFalse(NotchNowRow.isJoinable(late))
    }
}

/// What `NowStore` holds for the ambient row: the Join click, and the ranking that skips a running
/// meeting while a capture holds the leading wing.
@MainActor
final class NowStoreJoinTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_770_000_000)

    private func store() -> NowStore {
        NowStore(
            connectors: ConnectorInstanceStore(load: false),
            notes: NotesStore(
                fileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("now-store-test-\(UUID()).json"),
                load: false))
    }

    private func event(_ title: String, startsIn offset: TimeInterval, lasting: TimeInterval = 1800) -> DayEvent {
        DayEvent(
            id: title, title: title, start: now.addingTimeInterval(offset),
            end: now.addingTimeInterval(offset + lasting), isAllDay: false, calendarTitle: "Work",
            sourceTitle: "Google", instanceLabel: "Work",
            joinURL: URL(string: "https://acme.zoom.us/j/1"))
    }

    func testAJoinClickHidesTheEventAtOnce() {
        let store = store()
        store.seed(events: [event("Review", startsIn: 300)], now: now)
        XCTAssertEqual(store.item?.title, "Review")
        store.hideJoined(store.item!, now: now)
        XCTAssertNil(store.item, "the row does not wait for the minute tick")
        XCTAssertNil(store.itemWhileCapturing)
    }

    /// The set is on the store, not in a view: `reposition()` replaces the root view on a display
    /// change and a wake, and a minute tick and an EventKit re-read both rank again.
    func testTheHideSurvivesATickAReReadAndAWake() {
        let store = store()
        let review = event("Review", startsIn: 300)
        store.seed(events: [review], now: now)
        store.hideJoined(store.item!, now: now)

        store.recompute(now: now.addingTimeInterval(60))
        XCTAssertNil(store.item, "a minute tick")
        store.seed(events: [review], now: now.addingTimeInterval(120))
        XCTAssertNil(store.item, "a re-read of the same event")
        store.recompute(now: now.addingTimeInterval(300))
        XCTAssertNil(store.item, "it has started: rung 1 would take it, the hide still holds")
    }

    func testTheHideIsKeyedByTheOccurrenceAndForgottenWhenTheEventEnds() {
        let store = store()
        let review = event("Review", startsIn: 300, lasting: 1800)
        store.seed(events: [review], now: now)
        store.hideJoined(store.item!, now: now)
        XCTAssertEqual(store.hiddenJoins.keys.map(\.start), [review.start])

        store.recompute(now: review.end.addingTimeInterval(-1))
        XCTAssertEqual(store.hiddenJoins.count, 1)
        store.recompute(now: review.end)
        XCTAssertTrue(store.hiddenJoins.isEmpty, "pruned at the end of the event")
    }

    /// The hover Today column lists events, not the ladder's pick. A Join clicked there opens the
    /// same call, so the notch row stops naming it, even an event it was not naming yet. The
    /// column keeps the row.
    func testAJoinOnTheHoverColumnHidesThatEventOnTheNotchRow() {
        let store = store()
        let later = event("Planning", startsIn: 7200)
        store.seed(events: [later], now: now)
        XCTAssertNil(store.item, "two hours out is not on the notch")

        store.hideJoined(later, now: now)
        store.recompute(now: later.start.addingTimeInterval(-300))
        XCTAssertNil(store.item, "inside the horizon now, and still out")
        XCTAssertNil(store.itemWhileCapturing)
        XCTAssertEqual(store.timeline(now: now).compactMap(\.event).map(\.id), ["Planning"],
                       "the hover column keeps the event")
    }

    func testAJoinOnTheHoverColumnHidesTheNamedEventAtOnce() {
        let store = store()
        let review = event("Review", startsIn: 300)
        store.seed(events: [review, event("Retro", startsIn: 540)], now: now)
        XCTAssertEqual(store.item?.title, "Review")

        store.hideJoined(review, now: now)
        XCTAssertEqual(store.item?.title, "Retro", "the next one inside its horizon takes the row")
    }

    func testSigningOutForgetsTheDay() {
        let store = store()
        store.seed(events: [event("Review", startsIn: 300)], now: now)
        store.hideJoined(store.item!, now: now)
        store.stop()
        XCTAssertTrue(store.hiddenJoins.isEmpty)
        XCTAssertNil(store.item)
        XCTAssertNil(store.itemWhileCapturing)
    }

    func testAReminderCarriesNoJoinToHide() {
        let store = store()
        let late = NowItem(id: "reminder:x", kind: .reminderOverdue, title: "Rotate", at: now)
        store.hideJoined(late, now: now)
        XCTAssertTrue(store.hiddenJoins.isEmpty)
    }

    func testTheLeadingWingGetsTheNextRungWhileACaptureHoldsIt() {
        let store = store()
        store.seed(events: [event("Standup", startsIn: -120), event("Review", startsIn: 300)], now: now)
        XCTAssertEqual(store.item(capturing: false)?.title, "Standup")
        XCTAssertEqual(store.item(capturing: true)?.title, "Review")
    }
}
