import AVFoundation
import Foundation
import Observation

/// Where the recordings behind spoken notes live on disk.
///
/// Separate from the notes JSON on purpose: a WAV is orders of magnitude bigger
/// than the note it belongs to, and `NotesStore` rewrites its whole snapshot on
/// every keystroke-level mutation. Audio is written once and never rewritten, so
/// it gets its own directory and the note carries only a file name.
///
/// **Not synced.** `NotesSyncClient` pushes the note rows; the audio stays on the
/// Mac that recorded it, which is the same posture as the rest of the app — the
/// transcript leaves (it's text the user chose to store), the voice does not. A
/// note pulled from another Mac therefore has no `audio` field (`NotesStore.mergeRemote`
/// never takes one from the server), and a note whose file is gone answers
/// `playableURL` with nil, rather than presenting a play button that would do nothing.
enum NoteAudioStore {
    /// `…/Application Support/WhisperMaster/Notes/Audio/`.
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("WhisperMaster/Notes/Audio", isDirectory: true)
    }

    /// A stored name is never trusted as a path: only its last component is used, so a
    /// name such as `../../x` cannot point outside `directory` (or make `delete` remove it).
    static func url(for fileName: String) -> URL {
        let name = (fileName as NSString).lastPathComponent
        let safe = ["", ".", "..", "/"].contains(name) ? "invalid" : name
        return directory.appendingPathComponent(safe, isDirectory: false)
    }

    /// The on-disk URL for a note's recording, or nil when there's nothing playable
    /// — no audio field, or a file this Mac doesn't have (a synced note).
    static func playableURL(for note: Note) -> URL? {
        guard let audio = note.audio else { return nil }
        let url = self.url(for: audio.fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Write a WAV for `noteID` and return the `NoteAudio` to store on the note, or
    /// nil if it couldn't be written. Failure is never fatal: the note still saves,
    /// it just has no recording — the same "the optional thing can only help"
    /// posture as the cleanup model.
    static func save(wav: Data, durationMs: Int, for noteID: UUID) -> NoteAudio? {
        let fileName = "\(noteID.uuidString).wav"
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try wav.write(to: url(for: fileName), options: .atomic)
            return NoteAudio(fileName: fileName, durationMs: durationMs)
        } catch {
            Log.notes.error("note audio write failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Delete a note's recording. Called from the store's delete path — a
    /// soft-deleted note keeps its row as a sync tombstone, but there's no reason to
    /// keep megabytes of audio for a note the user threw away.
    static func delete(_ audio: NoteAudio?) {
        guard let audio else { return }
        try? FileManager.default.removeItem(at: url(for: audio.fileName))
    }
}

/// Plays back the recording behind a note — one at a time, app-wide.
///
/// **This is playback, not capture**, and it must stay that way: it touches only
/// `AVAudioPlayer` on a finished file. Nothing here goes near `AVAudioEngine` or a
/// Core Audio HAL property, which is what makes it safe to run beside
/// `MicrophoneCaptureService` (see the device-juggling prohibitions in the root
/// `CLAUDE.md`). Same reasoning that keeps `Speech/` separate from `Audio/`.
///
/// One player for the whole app, so starting a second note's audio stops the first
/// — two voices talking over each other is never what the user asked for.
///
/// Two ways to drive it. `toggle` is the sticky card's play and stop: a second tap
/// resets the recording. `togglePause`, `seek` and `setRate` are the meeting view's:
/// a pause keeps the position, and the file stays loaded until it ends or another
/// note takes the player. The position is **not observed** (`position(of:)` reads the
/// player), so the view polls it in a `TimelineView` and nothing publishes while paused.
@MainActor
@Observable
final class NoteAudioPlayer {
    /// The note currently sounding, so exactly one card can render as playing.
    private(set) var playingNoteID: UUID?
    /// The note whose file is loaded, playing or paused. Nil once it ends or is stopped.
    private(set) var loadedNoteID: UUID?
    /// 1, 1.5 or 2. Kept across files, so a speed chosen once holds for the next recording.
    private(set) var rate: Float = 1

    @ObservationIgnored private var player: AVAudioPlayer?
    /// Retained so the player isn't collected mid-playback, and so we can tell
    /// *our* completion from a stop we initiated.
    @ObservationIgnored private var delegate: PlaybackDelegate?

    func isPlaying(_ noteID: UUID) -> Bool { playingNoteID == noteID }

    /// Seconds into the loaded file, or 0 when this note is not loaded.
    func position(of noteID: UUID) -> TimeInterval {
        loadedNoteID == noteID ? player?.currentTime ?? 0 : 0
    }

    /// The loaded file's length, or 0 when this note is not loaded.
    func length(of noteID: UUID) -> TimeInterval {
        loadedNoteID == noteID ? player?.duration ?? 0 : 0
    }

    /// A seek target kept inside the file. Not-a-number and negative go to the start.
    nonisolated static func clamped(_ seconds: TimeInterval, length: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return 0 }
        return min(max(seconds, 0), max(length, 0))
    }

    /// Start (or restart) a note's recording. A second call for the note that's
    /// already sounding stops it, so the same button is play and pause.
    func toggle(_ note: Note) {
        if playingNoteID == note.id {
            stop()
            return
        }
        stop()
        guard load(note) else { return }
        player?.play()
        playingNoteID = note.id
    }

    /// Play, or pause and keep the position.
    func togglePause(_ note: Note) {
        if playingNoteID == note.id {
            player?.pause()
            playingNoteID = nil
            return
        }
        guard load(note) else { return }
        player?.play()
        playingNoteID = note.id
    }

    /// Move to `seconds`, kept inside the file. A paused note stays paused.
    func seek(_ note: Note, to seconds: TimeInterval) {
        guard load(note), let player else { return }
        player.currentTime = Self.clamped(seconds, length: player.duration)
    }

    /// Move to `seconds` and play from there. The click on a transcript time.
    func play(_ note: Note, from seconds: TimeInterval) {
        seek(note, to: seconds)
        guard loadedNoteID == note.id, playingNoteID != note.id else { return }
        player?.play()
        playingNoteID = note.id
    }

    func setRate(_ rate: Float) {
        self.rate = rate
        player?.rate = rate
    }

    /// Stop only if `noteID` is the loaded note. A view that goes away (or deletes its note) calls
    /// this so the recording does not play on with no control, and another note's player is left alone.
    func stopIfLoaded(_ noteID: UUID) {
        if loadedNoteID == noteID { stop() }
    }

    func stop() {
        player?.stop()
        player = nil
        delegate = nil
        playingNoteID = nil
        loadedNoteID = nil
    }

    /// Load a note's file, paused at the start, unless it is the one already loaded.
    /// `enableRate` is set before `prepareToPlay`, because the rate is ignored after it.
    @discardableResult
    private func load(_ note: Note) -> Bool {
        if loadedNoteID == note.id, player != nil { return true }
        guard let url = NoteAudioStore.playableURL(for: note) else { return false }
        stop()
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.enableRate = true
            player.prepareToPlay()
            player.rate = rate
            let delegate = PlaybackDelegate { [weak self] in
                // Hop to the main actor: AVAudioPlayer calls its delegate on an
                // arbitrary queue, and `playingNoteID` drives SwiftUI.
                Task { @MainActor in self?.finished(note.id) }
            }
            player.delegate = delegate
            self.delegate = delegate
            self.player = player
            loadedNoteID = note.id
            return true
        } catch {
            Log.notes.error("note audio playback failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Only clear the flag if the note that finished is still the one we think is
    /// playing — a stop followed immediately by a new play would otherwise let the
    /// old player's completion callback blank out the new one.
    private func finished(_ noteID: UUID) {
        guard playingNoteID == noteID else { return }
        stop()
    }

    private final class PlaybackDelegate: NSObject, AVAudioPlayerDelegate {
        private let onFinish: () -> Void
        init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }

        func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
            onFinish()
        }
    }
}
