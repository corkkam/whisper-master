# Notes (`Sources/WhisperMaster/Notes/`)

Loaded when Claude works under this directory. Moved verbatim out of the root
`CLAUDE.md`, which keeps the one-line prohibitions and a pointer here.

### Notes: the recording is part of the note (`Notes/`)

A note made by voice keeps **three** things, not one: the assistant's tidied
`title`/`body`, the **verbatim `transcript`**, and the **`audio`** of the dictation
that produced it. "Did it hear me right?" is the first question a spoken note
raises, and the recording is the only thing that answers it without asking the user
to trust either string. UI details are in `Sources/WhisperMaster/UI/CLAUDE.md`.

- **`Note`'s `Codable` conformance is hand-written and must stay that way.** Notes
  are already on disk (and in the sync dashboard) from before pinning, transcripts
  and audio existed, and the *synthesized* conformance treats a missing
  non-optional key as a decode error. `NotesStore.loadFromDisk` swallows that throw
  — so adding a bare `isPinned: Bool` would have silently emptied every existing
  user's notes rather than crashing. Every field added from here on uses
  `decodeIfPresent` with a default;
  `NoteVoiceModelTests.testALegacyNoteWithNoneOfTheNewKeysStillDecodes` is the lock.
- **The audio tee runs for every session, not just chord-armed ones.**
  `DictationViewModel.noteAudioWriter` starts in `startRecording` and is fed from
  `enqueueAudioBuffer` (the single mic choke point). It can't start at *arm* time
  because the chord can arm a session already in flight — fn pressed a hair before
  control — which would clip the opening word off exactly the notes people dictate
  fastest. Cost is a mono int16 downmix per buffer, nothing beside Parakeet. It's
  bounded (`noteAudioMaxMs`, 5 min) so a latched hands-free session can't grow the
  heap all afternoon, and a `defer` in the stop task drops the samples for any
  session that didn't become a note.
- **This is collection, not a second capture.** The buffer is already in hand from
  the one existing tap; nothing here touches a device or `AVAudioEngine`, so it
  stays clear of the device-juggling prohibitions above. Playback
  (`NoteAudioPlayer`) is `AVAudioPlayer` on a finished file — the same
  `Speech/`-vs-`Audio/` separation.
- **Both note-creation paths carry the voice context.** The agent path
  (`LocalToolRunner.createNote`, the common case when the 3B is loaded) gets it via
  `LocalToolRunner.VoiceContext`; the deterministic fallback
  (`DictationViewModel.createNote`) passes it directly. The audio closure is
  `takeAudio`-shaped because the recording is **consumed on first use** — one
  capture yields one recording, attached to whichever note it produced.
- **Audio is deliberately not synced.** `NotesSyncClient` pushes the rows; the WAV
  stays on the Mac that recorded it. So a note that synced from another Mac has no
  `audio` (see the merge rule below), and `NoteAudioStore.playableURL` also returns nil
  for a name whose file is gone, rather than rendering a play button that does
  nothing. Deleting a note keeps the row as a sync tombstone but deletes
  the recording outright — it's the biggest thing the app writes and there's nothing
  for another Mac to reconcile. It also blanks `title`, `body` and `transcript`, so the
  tombstone syncs blank. (A tombstone that synced before 1.5.1 still holds its text on
  the server; it is not scrubbed.)
- **A sync pull never touches the on-device fields** (`NotesStore.mergeRemote`). The
  server stores title, body and dates only, so a pulled `Note` decodes with no
  transcript, no audio and a default colour. When the remote copy wins, the stored row
  keeps its own `transcript`, `audio`, `isPinned` and `colorIndex`. A new remote id
  gets `audio` and `transcript` nil. Before 1.5.1 the remote row replaced the whole
  note, so the first edit from another Mac erased a meeting's transcript and recording
  on the Mac that made them. A remote tombstone deletes the recording on this Mac
  (`NoteAudioStore.delete`), clears `audio` and `transcript`, and blanks the text.
  `NotesStoreTests` locks each of these.
- **Anything that reads a note and writes it later uses `NotesStore.updateNote(_:_:)`,
  never `upsertNote`.** `upsertNote` writes the caller's whole copy, so a stale copy
  overwrites a newer rename, pin or edit and brings back a deleted note. `updateNote`
  runs the change on the stored row, stamps `updatedAt`, marks it dirty, and does
  nothing for a missing or deleted note. The note editor saves an existing note
  through it (title and body only), and the meeting notes pass uses it for its
  second write. `upsertNote` stays for a note that has no stored row yet.
- **`NoteAudioPlayer` plays one recording and keeps its position.** Besides `toggle` (play, stop, back to the start:
  the sticky card), it has `togglePause` (keeps the file loaded and the position), `seek(_:to:)` (loads paused, never
  starts playback), `play(_:from:)` and `setRate` (1, 1.5 or 2, kept for the next file). `load` sets `enableRate = true`
  before `prepareToPlay()`, because a rate set after is ignored. A seek goes through `clamped(_:length:)`, so a time
  past the end, a negative one, `nan` or infinity stays inside the file. The position is **not observed**: the meeting
  view reads `position(of:)` and `length(of:)` inside a `TimelineView` (every 0.25 s), so nothing publishes while the
  player is paused. `stopIfLoaded(_:)` stops only when that note is the loaded one: the meeting view calls it before it deletes
  the note and when it disappears, so a recording never plays on with no control and no note. `NoteAudioPlayerTests` writes a one-second WAV and removes it.
- **A stored recording name is never trusted as a path.** `NoteAudioStore.url(for:)`
  keeps only the last path component, so `../../x` cannot leave the audio folder or
  make `delete` remove something else. `NoteWire` is internal so a test can lock its
  six keys (`id`, `title`, `body`, `createdAt`, `updatedAt`, `deletedAt`).
- **The stored note format is locked to the 1.5.0 key set.** `Note` encodes ten keys (`id`, `title`,
  `body`, `createdAt`, `updatedAt`, `deletedAt`, `isPinned`, `transcript`, `audio`, `colorIndex`),
  `NoteAudio` two, `NoteWire` six. The meeting note view adds no field: `MeetingNoteReader` reads a meeting note
  from `body` and `transcript` (`Meetings/CLAUDE.md`). `MeetingNoteReaderTests` locks the key sets and loads a
  literal 1.5.0 notes file. A new key is a data-format decision, because stable and beta share one notes file
  and an older build erases a key it does not know.
