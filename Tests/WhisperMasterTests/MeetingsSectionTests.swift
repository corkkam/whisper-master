import XCTest
@testable import WhisperMaster

/// The Meetings page: where it sits in the sidebar, when it opens, and how it
/// tells a meeting note from any other note.
@MainActor
final class MeetingsSectionTests: XCTestCase {
    func testMeetingsIsAPrimarySectionRightAfterNotes() throws {
        let notes = try XCTUnwrap(SettingsSection.primary.firstIndex(of: .notes))
        XCTAssertEqual(SettingsSection.primary[notes + 1], .meetings)
        XCTAssertTrue(SettingsSection.meetings.isPrimary)
        XCTAssertFalse(SettingsSection.secondary.contains(.meetings))
    }

    /// One flag decides: the tray item, call detection and this page open together.
    func testMeetingsOpensWithTheMeetingNotesFlag() {
        XCTAssertEqual(SettingsSection.meetings.isAvailable, FeatureFlags.meetingNotesAvailable)
    }

    /// After a sign-out the live store holds no account, so a finished meeting
    /// must not be filed there. Only the choice is tested: the other store reads
    /// the owner's file under Application Support.
    func testAMeetingNoteGoesToTheAccountThatTookIt() {
        let live = NotesStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).json"),
            load: false)
        XCTAssertTrue(MeetingController.notesStore(for: nil, live: live) === live)
        live.activate(userID: "user_a")
        XCTAssertTrue(MeetingController.notesStore(for: "user_a", live: live) === live)
        XCTAssertFalse(MeetingController.notesStore(for: "user_b", live: live) === live,
                       "another account is active")
        live.deactivate()
        XCTAssertFalse(MeetingController.notesStore(for: "user_a", live: live) === live,
                       "signed out: the note must not go to the store that loads nothing")
    }

    func testDeletingAMeetingNoteWarnsAboutTheTranscriptAndRecording() {
        let here = NotesSettingsView.deleteMeetingNoteMessage(hasLocalRecording: true)
        XCTAssertEqual(here, "Deletes the notes, the transcript and the recording. This cannot be undone.")
        let elsewhere = NotesSettingsView.deleteMeetingNoteMessage(hasLocalRecording: false)
        XCTAssertEqual(elsewhere, here
            + " This also deletes the recording and transcript on the Mac that recorded it.")
    }

    func testAMeetingNoteIsToldByItsM4aRecording() {
        func note(_ audio: NoteAudio?) -> Note { Note(title: "Weekly sync", audio: audio) }
        XCTAssertTrue(MeetingsSettingsView.isMeetingNote(
            note(NoteAudio(fileName: "\(UUID().uuidString).m4a", durationMs: 60_000))))
        XCTAssertFalse(MeetingsSettingsView.isMeetingNote(
            note(NoteAudio(fileName: "\(UUID().uuidString).wav", durationMs: 4_000))),
            "a dictated note's recording is a WAV")
        XCTAssertFalse(MeetingsSettingsView.isMeetingNote(note(nil)))
    }
}
