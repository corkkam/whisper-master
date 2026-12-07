import XCTest

@testable import WhisperMaster

/// The Meetings list's rules, which are pure: which notes list, in which order, under which day,
/// what a row says and what a search keeps. The page itself is checked in the `meetings-*` snapshots.
@MainActor
final class MeetingListModelTests: XCTestCase {
    typealias Model = MeetingListModel

    private let utc = TimeZone(identifier: "UTC")!
    private let locale = Locale(identifier: "en_GB")
    /// Thu 3 Dec 2026, 15:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_796_292_000 + 5 * 3600)
    private let recording = NoteAudio(fileName: "a.m4a", durationMs: 31 * 60_000)

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        calendar.locale = locale
        return calendar
    }

    private func hoursAgo(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }

    private func meeting(
        _ title: String = "Sync", body: String = "", filed: Date? = nil, transcript: String? = nil,
        audio: NoteAudio? = NoteAudio(fileName: "a.m4a", durationMs: 31 * 60_000)
    ) -> Note {
        let date = filed ?? hoursAgo(1)
        return Note(title: title, body: body, createdAt: date, updatedAt: date, transcript: transcript, audio: audio)
    }

    private let written = """
        ## Summary
        - The team moved the launch to Friday.

        ## Action items
        - [ ] Priya: send the copy
        - [x] Book the room
        - [ ]\u{20}
        - None

        \(MeetingNotesGenerator.notesFooter)

        ## My notes
        - [ ] a task I typed
        """

    private func row(_ note: Note, inFlight: Set<UUID> = [], modelInstalled: Bool = true) -> Model.Row {
        Model.row(of: note, inFlight: inFlight, modelInstalled: modelInstalled, locale: locale, timeZone: utc)
    }

    // MARK: - Which notes, in which order

    func testOnlyLiveMeetingNotesAreListed() {
        var gone = meeting("Deleted")
        gone.deletedAt = now
        let typed = Note(title: "Groceries", body: "milk and eggs")
        let listed = Model.meetings(in: [meeting("Kept"), gone, typed])
        XCTAssertEqual(listed.map(\.title), ["Kept"])
    }

    func testTheListSortsByWhenItWasFiledNotByTheLastEdit() {
        let older = meeting("Older", filed: hoursAgo(30))
        let newer = meeting("Newer", filed: hoursAgo(2))
        var ticked = older
        ticked.updatedAt = now  // a tick on an action item or a rename
        XCTAssertEqual(Model.meetings(in: [ticked, newer]).map(\.title), ["Newer", "Older"])
    }

    func testMeetingsFiledAtTheSameTimeKeepOneOrder() {
        let notes = (1...5).map { meeting("M\($0)", filed: hoursAgo(1)) }
        XCTAssertEqual(Model.meetings(in: notes).map(\.id), Model.meetings(in: notes.reversed()).map(\.id))
    }

    // MARK: - Search

    func testASearchReadsTheTitleTheBodyAndTheLocalTranscript() {
        let note = meeting("Design review", body: "## Summary\nPricing moves to Friday.",
                           transcript: "[00:12] You: What about the annual plan discount?")
        XCTAssertTrue(Model.matches(note, query: "design"))
        XCTAssertTrue(Model.matches(note, query: "pricing"))
        XCTAssertTrue(Model.matches(note, query: "annual plan"))
        XCTAssertFalse(Model.matches(note, query: "zebra"))
    }

    func testASearchIgnoresCaseAndAccentsAndNeedsEveryWord() {
        let note = meeting("Café sync", body: "Budget for the offsite")
        XCTAssertTrue(Model.matches(note, query: "  CAFE  "))
        XCTAssertTrue(Model.matches(note, query: "budget CAFÉ"), "words may sit in different fields")
        XCTAssertFalse(Model.matches(note, query: "budget zebra"))
    }

    func testAnEmptyOrBlankSearchKeepsEveryMeeting() {
        XCTAssertTrue(Model.matches(meeting(), query: ""))
        XCTAssertTrue(Model.matches(meeting(), query: "   "))
    }

    func testANoteFromAnotherMacIsFoundByItsBodyAlone() {
        let note = meeting("Standup", body: "## Summary\nLaunch is on track.\n\n\(MeetingNotesGenerator.notesFooter)",
                           transcript: nil, audio: nil)
        XCTAssertTrue(Model.matches(note, query: "on track"))
        XCTAssertFalse(Model.matches(note, query: "annual"))
    }

    func testTheSearchWaitsTwoHundredMilliseconds() {
        XCTAssertEqual(Model.searchDebounce, .milliseconds(200))
    }

    // MARK: - A row

    func testARowSaysWhenAndHowLongFromTheRecording() {
        let note = meeting(body: written, filed: Date(timeIntervalSince1970: 1_796_292_000 + 31 * 60))
        XCTAssertEqual(row(note).when, "10:00 · 31 min")
    }

    func testTheSummaryLineIsTheFirstLineUnderSummaryWithNoListMark() {
        XCTAssertEqual(row(meeting(body: written)).summaryLine, "The team moved the launch to Friday.")
        XCTAssertEqual(Model.summaryLine(in: MeetingNoteReader.sections(of: "## Summary\n\nPlain text first.\n- Then a bullet")),
                       "Plain text first.")
    }

    func testThereIsNoSummaryLineWithoutASummarySection() {
        XCTAssertNil(row(meeting(body: MeetingNotesGenerator.writingNotice)).summaryLine)
        XCTAssertNil(row(meeting(body: "## Decisions\n- Ship Friday.\n\n\(MeetingNotesGenerator.notesFooter)")).summaryLine)
        XCTAssertNil(row(meeting(body: "## Summary\n- [ ] a task\n\n\(MeetingNotesGenerator.notesFooter)")).summaryLine)
    }

    func testASummaryTypedUnderMyNotesIsNotTheSummary() {
        let body = "\(MeetingNotesGenerator.writingNotice)\n\n## My notes\n## Summary\nSomething I typed"
        XCTAssertNil(row(meeting(body: body)).summaryLine)
    }

    func testTheChipCountsOnlyOpenBoxesUnderActionItems() {
        // One open box with text. The ticked box, the empty box, "None" and the typed block do not count.
        XCTAssertEqual(row(meeting(body: written)).todo, "1 to do")
        let two = "## Action items\n- [ ] One\n- [ ] Two\n\n\(MeetingNotesGenerator.notesFooter)"
        XCTAssertEqual(row(meeting(body: two)).todo, "2 to do")
        let none = "## Action items\n- None\n\n\(MeetingNotesGenerator.notesFooter)"
        XCTAssertNil(row(meeting(body: none)).todo)
    }

    func testAnUntitledMeetingIsCalledMeeting() {
        XCTAssertEqual(row(meeting("  ", body: written)).title, "Meeting")
    }

    // MARK: - The state chip

    func testTheStateChipNamesWhatIsMissingFromTheSummary() {
        let transcript = "[00:01] You: hello there"
        let writing = meeting(body: MeetingNotesGenerator.writingNotice, transcript: transcript)
        XCTAssertEqual(row(writing, inFlight: [writing.id]).stateChip, "Writing summary")
        XCTAssertEqual(row(writing).stateChip, "Summary not finished", "the pass is not running here")
        XCTAssertEqual(row(writing, modelInstalled: false).stateChip, "No summary", "no model to finish it")
        let failed = meeting(body: MeetingNotesGenerator.notesFailedBody(ownNotes: "", warning: nil, hasAudio: true),
                             transcript: transcript)
        XCTAssertEqual(row(failed).stateChip, "No summary")
        let short = meeting(body: MeetingNotesGenerator.shortTranscriptBody(ownNotes: "", hasAudio: true),
                            transcript: transcript)
        XCTAssertEqual(row(short).stateChip, "No summary")
    }

    func testAWrittenSummaryHasNoChipUnlessTheMeetingWasRecordedOnAnotherMac() {
        XCTAssertNil(row(meeting(body: written)).stateChip)
        let elsewhere = meeting(body: written, transcript: nil, audio: nil)
        XCTAssertEqual(row(elsewhere).stateChip, "Recorded on another Mac")
    }

    func testASummaryBeingWrittenOnAnotherMacStillReadsAsWriting() {
        let elsewhere = meeting(body: MeetingNotesGenerator.writingNotice, transcript: nil, audio: nil)
        XCTAssertEqual(row(elsewhere).stateChip, "Writing summary")
    }

    // MARK: - Day groups

    private func groups(_ notes: [Note]) -> [Model.DayGroup] {
        Model.groups(of: Model.meetings(in: notes), inFlight: [], modelInstalled: true,
                     now: now, calendar: calendar, locale: locale)
    }

    func testMeetingsGroupUnderTodayYesterdayAndADate() {
        let result = groups([
            meeting("Today late", filed: hoursAgo(1)),
            meeting("Today early", filed: hoursAgo(6)),
            meeting("Yesterday", filed: hoursAgo(24)),
            meeting("Two days", filed: hoursAgo(48)),
            meeting("Last year", filed: now.addingTimeInterval(-400 * 86_400)),
        ])
        XCTAssertEqual(result.count, 4)
        XCTAssertEqual(result[0].title, "Today")
        XCTAssertEqual(result[0].rows.map(\.title), ["Today late", "Today early"])
        XCTAssertEqual(result[1].title, "Yesterday")
        XCTAssertTrue(result[2].title.contains("1 Dec"), result[2].title)
        XCTAssertFalse(result[2].title.contains("2026"), "this year has no year")
        XCTAssertTrue(result[3].title.contains("29 Oct 2025"), result[3].title)
    }

    func testADayChangesAtLocalMidnightNotAt24Hours() {
        // 23:30 yesterday is 15.5 hours before 15:00 today, and 00:10 today is 14.8 hours before it.
        let lateLastNight = Date(timeIntervalSince1970: 1_796_292_000 - 10.5 * 3600)
        let justAfterMidnight = Date(timeIntervalSince1970: 1_796_292_000 - 9.8 * 3600)
        XCTAssertEqual(groups([meeting(filed: lateLastNight)]).first?.title, "Yesterday")
        XCTAssertEqual(groups([meeting(filed: justAfterMidnight)]).first?.title, "Today")
    }

    func testNoMeetingIsLeftOutOfTheList() {
        let notes = (0..<40).map { meeting("M\($0)", filed: hoursAgo(Double($0) * 7)) }
        XCTAssertEqual(groups(notes).flatMap(\.rows).count, 40)
    }

    // MARK: - The words on the page

    func testTheEmptyPageSaysThreeThingsAndTheLiveCardCountsWholeMinutes() {
        XCTAssertEqual(MeetingsSettingsView.intro.count, 3)
        let start = now.addingTimeInterval(-14 * 60 - 59)
        XCTAssertEqual(MeetingNoteText.runningLength(since: start, now: now), "14 min")
        XCTAssertEqual(MeetingNoteText.runningLength(since: now.addingTimeInterval(-20), now: now), "under 1 min")
        XCTAssertEqual(MeetingNoteText.runningLength(since: now.addingTimeInterval(-65 * 60), now: now), "1 h 5 min")
        XCTAssertEqual(MeetingNoteText.runningLength(since: now.addingTimeInterval(60), now: now), "under 1 min")
    }

    func testTheTimeLineHasNoLengthWithoutARecording() {
        let filed = Date(timeIntervalSince1970: 1_796_292_000)
        XCTAssertEqual(MeetingNoteText.timeLine(createdAt: filed, audio: nil, locale: locale, timeZone: utc), "10:00")
    }
}
