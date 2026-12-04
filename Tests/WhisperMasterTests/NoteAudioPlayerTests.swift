import AVFoundation
import XCTest

@testable import WhisperMaster

/// The meeting view's player: seek kept inside the file, pause that keeps the position, a rate that
/// holds. A real one-second file is written to the audio folder and removed after.
@MainActor
final class NoteAudioPlayerTests: XCTestCase {
    func testASeekIsClampedToTheFile() {
        XCTAssertEqual(NoteAudioPlayer.clamped(-5, length: 60), 0)
        XCTAssertEqual(NoteAudioPlayer.clamped(30, length: 60), 30)
        XCTAssertEqual(NoteAudioPlayer.clamped(999, length: 60), 60)
        XCTAssertEqual(NoteAudioPlayer.clamped(.nan, length: 60), 0)
        XCTAssertEqual(NoteAudioPlayer.clamped(.infinity, length: 60), 0)
        XCTAssertEqual(NoteAudioPlayer.clamped(10, length: 0), 0)
    }

    func testANoteThatIsNotLoadedHasNoPositionOrLength() {
        let player = NoteAudioPlayer()
        XCTAssertEqual(player.position(of: UUID()), 0)
        XCTAssertEqual(player.length(of: UUID()), 0)
        XCTAssertEqual(player.rate, 1)
    }

    func testSeekLoadsPausedKeepsThePositionAndStaysInsideTheFile() throws {
        let (note, cleanup) = try silentNote(seconds: 1)
        defer { cleanup() }
        let player = NoteAudioPlayer()
        player.seek(note, to: 0.5)
        XCTAssertEqual(player.loadedNoteID, note.id)
        XCTAssertNil(player.playingNoteID, "a seek does not start playback")
        XCTAssertEqual(player.length(of: note.id), 1, accuracy: 0.05)
        XCTAssertEqual(player.position(of: note.id), 0.5, accuracy: 0.05)
        player.seek(note, to: 999)
        XCTAssertLessThanOrEqual(player.position(of: note.id), player.length(of: note.id))
        player.seek(note, to: -3)
        XCTAssertEqual(player.position(of: note.id), 0, accuracy: 0.05)
        player.stop()
        XCTAssertNil(player.loadedNoteID)
    }

    func testTheRateHoldsAcrossAFileLoadedAfterIt() throws {
        let (note, cleanup) = try silentNote(seconds: 1)
        defer { cleanup() }
        let player = NoteAudioPlayer()
        player.setRate(1.5)
        player.seek(note, to: 0)
        XCTAssertEqual(player.rate, 1.5)
    }

    func testAPausedNoteIsNotPlayingAndStaysLoaded() throws {
        let (note, cleanup) = try silentNote(seconds: 1)
        defer { cleanup() }
        let player = NoteAudioPlayer()
        player.togglePause(note)
        player.togglePause(note)
        XCTAssertNil(player.playingNoteID)
        XCTAssertEqual(player.loadedNoteID, note.id, "a pause keeps the file loaded")
        player.stop()
    }

    func testStopIfLoadedStopsOnlyTheLoadedNote() throws {
        let (note, cleanup) = try silentNote(seconds: 1)
        defer { cleanup() }
        let player = NoteAudioPlayer()
        player.togglePause(note)
        XCTAssertEqual(player.playingNoteID, note.id)
        player.stopIfLoaded(UUID())
        XCTAssertEqual(player.playingNoteID, note.id, "another note's id leaves the player alone")
        XCTAssertEqual(player.loadedNoteID, note.id)
        player.stopIfLoaded(note.id)
        XCTAssertNil(player.playingNoteID, "the deleted or closed note stops sounding")
        XCTAssertNil(player.loadedNoteID, "and the player lets go of its file")
    }

    private func silentNote(seconds: Int) throws -> (Note, () -> Void) {
        let rate = 8_000
        let bytes = rate * seconds * 2
        var data = Data()
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + bytes))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); put(UInt32(bytes))
        data.append(Data(count: bytes))
        let name = "player-test-\(UUID().uuidString).wav"
        try FileManager.default.createDirectory(at: NoteAudioStore.directory, withIntermediateDirectories: true)
        let url = NoteAudioStore.url(for: name)
        try data.write(to: url)
        let note = Note(transcript: "[00:01] You: hi", audio: NoteAudio(fileName: name, durationMs: seconds * 1000))
        return (note, { try? FileManager.default.removeItem(at: url) })
    }
}
