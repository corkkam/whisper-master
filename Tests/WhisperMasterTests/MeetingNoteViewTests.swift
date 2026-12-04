import XCTest

@testable import WhisperMaster

/// The meeting view's words, choices and rows, which are pure. The view itself is checked in the
/// `meeting-view-*` snapshots.
final class MeetingNoteViewTests: XCTestCase {
    typealias Text = MeetingNoteText

    private func state(_ kind: MeetingNoteReader.Kind, elsewhere: Bool = false) -> MeetingNoteReader.State {
        .init(kind: kind, lowConfidence: false, recordedElsewhere: elsewhere)
    }

    // MARK: - One primary button per state

    func testEachStateHasTheOnePrimaryButtonTheDecisionNames() {
        XCTAssertEqual(Text.primaryAction(for: state(.written)), .copySummary)
        for kind in [MeetingNoteReader.Kind.interrupted, .failed, .nothingClear] {
            XCTAssertEqual(Text.primaryAction(for: state(kind)), .writeAgain, "\(kind)")
        }
        XCTAssertEqual(Text.primaryAction(for: state(.noModel)), .installModel)
        for kind in [MeetingNoteReader.Kind.writing, .tooShort, .noSpeech] {
            XCTAssertNil(Text.primaryAction(for: state(kind)), "\(kind)")
        }
    }

    func testANoteRecordedOnAnotherMacNeverOffersAWriteOrAnInstall() {
        for kind in [MeetingNoteReader.Kind.interrupted, .failed, .nothingClear, .noModel] {
            XCTAssertNil(Text.primaryAction(for: state(kind, elsewhere: true)), "\(kind)")
        }
        XCTAssertEqual(Text.primaryAction(for: state(.written, elsewhere: true)), .copySummary)
    }

    func testAWriteNeedsTheStoredTranscriptAndEnoughSpeech() {
        let words = (1...40).map { "word\($0)" }.joined(separator: " ")
        XCTAssertTrue(Text.canRewrite(Note(transcript: "[00:01] You: \(words)")))
        XCTAssertFalse(Text.canRewrite(Note(transcript: "[00:01] You: too short")))
        XCTAssertFalse(Text.canRewrite(Note(transcript: nil)))
    }

    // MARK: - The writing label

    func testTheWritingLabelNamesThePartAndNeverPassesTheTotal() {
        let writing = state(.writing)
        XCTAssertEqual(Text.statusLine(for: writing, progress: .init(index: 2, total: 7)),
                       "Writing summary, part 3 of 7")
        XCTAssertEqual(Text.statusLine(for: writing, progress: .init(index: 9, total: 7)),
                       "Writing summary, part 7 of 7")
        XCTAssertEqual(Text.statusLine(for: writing, progress: nil), "Writing summary")
        XCTAssertNotNil(Text.statusLine(for: state(.interrupted), progress: nil))
        XCTAssertNil(Text.statusLine(for: state(.written), progress: nil))
    }

    func testTheStalePlaceholderLineIsHiddenOnlyWhileWritingOrInterrupted() {
        let line = MeetingNotesGenerator.writingNotice
        XCTAssertTrue(Text.isHiddenNotice(line, state(.writing)))
        XCTAssertTrue(Text.isHiddenNotice(line, state(.interrupted)))
        XCTAssertFalse(Text.isHiddenNotice(line, state(.written)))
        XCTAssertFalse(Text.isHiddenNotice(MeetingNotesGenerator.noModelNotice, state(.writing)))
    }

    func testTheLowConfidenceLineIsTheOneWarningRow() {
        XCTAssertTrue(Text.isWarning("  " + MeetingNotesGenerator.lowConfidenceNotice + " "))
        XCTAssertFalse(Text.isWarning("The speech was hard to recognise."))
    }

    // MARK: - The header

    func testTheWhenLineIsTheStartTimeAndTheLength() {
        let start = Date(timeIntervalSince1970: 1_796_292_000)  // Thu 3 Dec 2026, 10:00 UTC
        let audio = NoteAudio(fileName: "a.m4a", durationMs: 31 * 60_000)
        let line = Text.whenLine(createdAt: start.addingTimeInterval(31 * 60), audio: audio,
                                 locale: Locale(identifier: "en_GB"), timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertTrue(line.contains("Thu"), line)
        XCTAssertTrue(line.contains("3 Dec"), line)
        XCTAssertTrue(line.contains("10:00"), line)
        XCTAssertTrue(line.hasSuffix(" · 31 min"), line)
    }

    func testANoteWithNoRecordingShowsItsFilingTimeAndNoLength() {
        let line = Text.whenLine(createdAt: Date(timeIntervalSince1970: 1_796_292_000), audio: nil,
                                 locale: Locale(identifier: "en_GB"), timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertTrue(line.contains("10:00"), line)
        XCTAssertFalse(line.contains("min"), line)
    }

    func testLengthsReadInMinutesThenHours() {
        XCTAssertEqual(Text.lengthText(20_000), "under 1 min")
        XCTAssertEqual(Text.lengthText(31 * 60_000), "31 min")
        XCTAssertEqual(Text.lengthText(65 * 60_000), "1 h 5 min")
    }

    func testThePrivacyLineIsTrueOnAMacWithNoFilesAndWithSyncOff() {
        XCTAssertEqual(Text.privacyLine(recordedElsewhere: false, syncOn: true),
                       "The recording and transcript are on this Mac. The written summary syncs to your account.")
        XCTAssertTrue(Text.privacyLine(recordedElsewhere: true, syncOn: true)
            .contains("on the Mac that recorded this meeting"))
        XCTAssertFalse(Text.privacyLine(recordedElsewhere: false, syncOn: false).contains("syncs to your account"))
    }

    func testTheClockReadsLikeTheStoredStamp() {
        XCTAssertEqual(Text.clock(0), "0:00")
        XCTAssertEqual(Text.clock(751), "12:31")
        XCTAssertEqual(Text.clock(1860), "31:00")
        XCTAssertEqual(Text.clock(3723), "1:02:03")
        XCTAssertEqual(Text.clock(-4), "0:00")
        XCTAssertEqual(Text.clock(.nan), "0:00")
    }

    // MARK: - Transcript rows

    func testALongTurnIsManyRowsAndOnlyTheFirstCarriesTheHeader() {
        let sentence = "This is one sentence of eight words. "
        let long = String(repeating: sentence, count: 60)  // 480 words
        let rows = MeetingTranscriptTab.rows(for: "[00:05] You: short\n\n[00:40] Others: \(long)")
        XCTAssertEqual(rows.first?.text, "short")
        let others = rows.filter { $0.turn.speaker == .others }
        XCTAssertGreaterThan(others.count, 1)
        XCTAssertEqual(others.map(\.showsHeader), [true] + Array(repeating: false, count: others.count - 1))
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "row ids are unique")
    }

    func testAnEmptyTranscriptHasNoRows() {
        XCTAssertTrue(MeetingTranscriptTab.rows(for: "").isEmpty)
    }

    // MARK: - Which id opens the view

    func testARequestedIdOpensOnlyAStoredLiveMeetingNote() {
        let meeting = Note(title: "Standup", body: "## Summary\nOK\n\n\(MeetingNotesGenerator.notesFooter)")
        let plain = Note(title: "Wifi", body: "basalt-harbour-19")
        var deleted = Note(title: "Gone", body: "")
        deleted.deletedAt = Date()
        let notes = [meeting, plain, deleted]
        XCTAssertEqual(MeetingNoteReader.openableMeeting(id: meeting.id, in: notes)?.id, meeting.id)
        XCTAssertNil(MeetingNoteReader.openableMeeting(id: plain.id, in: notes), "a typed note is not a meeting")
        XCTAssertNil(MeetingNoteReader.openableMeeting(id: deleted.id, in: notes))
        XCTAssertNil(MeetingNoteReader.openableMeeting(id: UUID(), in: notes))
    }

    func testALongTurnStampedWithinFiveSecondsOfTheEndOffersNoSeek() {
        let long = String(repeating: "word ", count: 130)
        let stop = MeetingNoteReader.Turn(index: 0, speaker: .others, seconds: 596, text: long)
        XCTAssertNil(MeetingNoteReader.seekTime(for: stop, duration: 600))
        let short = MeetingNoteReader.Turn(index: 0, speaker: .others, seconds: 596, text: "a few words")
        XCTAssertEqual(MeetingNoteReader.seekTime(for: short, duration: 600), 596 - MeetingNoteReader.seekLead)
        let earlier = MeetingNoteReader.Turn(index: 0, speaker: .others, seconds: 560, text: long)
        XCTAssertNotNil(MeetingNoteReader.seekTime(for: earlier, duration: 600))
    }

    func testTheTimeClickIsOffUntilTheRealCallPassesTheSeekBar() {
        // Flip `timeClickSeeks` only with the "play 10 lines" result in the session record.
        XCTAssertFalse(MeetingNoteReader.timeClickSeeks)
    }
}
