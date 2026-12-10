# Meetings (`Sources/WhisperMaster/Meetings/`)

Meeting notes: notice a call, offer to take notes on the notch, record both
sides, show a live transcript, and file a `Note` with the summary, the local
transcript and the recording. Open on every channel (stable, beta and dev) since
2026-12-03, by owner decision (`FeatureFlags.meetingNotesAvailable`). It is visible
by default: the notch offer, the Meetings page, the Today page and the tray item
all start it.

## Flow

`MeetingController` (on `AppState.meetings`, started once a user is signed in: meeting notes are the account's, `AccountFeature.assistant`) polls every 2 s:
`AudioOutputActivity.runningInputBundleIDs()` -> `BrowserMeetingProbe` for browsers
-> `CallDetector` (pure, debounced) -> `prompt` -> `NotchMeetingPromptBanner`.
"Take notes" -> `MeetingSession`: own `MicrophoneCaptureService` ("You") +
`SystemAudioTap` ("Others") -> one `MeetingAudioStream` each (resample to 16 kHz,
write to disk, own Parakeet transcriber) -> `MeetingTranscript`. Stop (button, tray,
or the call app releasing the mic for 15 s) -> mix to `<noteID>.m4a`, file the note,
then `MeetingNotesGenerator` map-reduces the transcript on the general model and
rewrites the note body (only past a word minimum, see "The notes pass" below).

## Rules that are not obvious

- **Every start goes through `MeetingController.requestNotes()`.** `AppDelegate`
  wires it to `startMeetingNotes()`, which enforces `AccountFeature.assistant` and
  shows "Sign in to take meeting notes". A new button calls `requestNotes()`. It
  never calls the session directly.
- **The notch stops a meeting in two steps.** A click on the leading dot opens the stop band, and "Stop and save notes" calls `stopNotes()` (`AppState.stopMeetingFromNotch`). "Show live notes" calls `showLiveWindow()`. The dot is there until `session.stop` returns, because it reads `holdsCapture`. Rules, and the click test that is still open on hardware: `UI/CLAUDE.md`.
- **`MeetingController.holdsCapture` is what the notch and the tray read, not `isRecording`.**
  It is `session != nil || captureClosing > 0`. `stopNotes()` raises `captureClosing` in the
  same step that clears `session` and lowers it right after `session.stop(noteID:)` returns,
  not at the end of note filing (that runs a model for a minute with nothing recording). A
  failed `takeNotes` leaves both clear. A new reader of "is a capture open" uses this.
  `captureStartedAt` keeps the minutes counting through the close.
- **A sign-out does not end a meeting, but it stops detection.** `stopAccountServices()`
  calls `MeetingController.stopDetection()`: the poll stops and the offer is dropped. A
  running session is left alone, so the person ends it from the tray, Today or the live
  window. The note is filed to the account that started the meeting
  (`MeetingController.notesStore(for:live:)`). After a sign-out the live store holds no
  account, so the note goes to that account's own file, and `activate(userID:)` loads it
  at the next sign-in. A call that ends after a sign-out no longer stops the meeting by
  itself.
- **Detection is read-only Core Audio.** It reads the process list; it sets no HAL
  property. Our own process is excluded by PID, so our own dictation and our own
  meeting recording never look like a call.
- **A browser on the mic that is the only app playing sound is a call**, named after the
  browser ("Safari call", `MeetingAppCatalog.browserName`). A tab title still wins and names
  the service, and a calendar meeting still counts. So `gatherEvidence` reads the output
  process list when a browser is on the mic, not only for Slack, WhatsApp or Telegram.
  **The browser's output counts only while no other process plays** (`CallDetector.playsAlone`),
  because a browser opens a silent output stream of its own whenever another app plays, this
  app reading an answer aloud included (`Media/CLAUDE.md`). Our own bundle id counts as
  another process here. Without this, Chrome voice typing while Music plays offered "Chrome
  call", and "never for Chrome call" then silenced the whole Chrome family. The note reads
  "Chrome on mic, other app playing, no title match". Cost: a real Meet call in Chrome while
  Music plays needs a tab title or a calendar event. Still open: "never for this app" on a
  generic "<Browser> call" silences the whole browser family; the offer does not say so. The Meet title match takes any dash (hyphen, en dash, em
  dash) after "Meet", or the room code shape `abc-defg-hij`. A slug such as `new-test-run`
  in a title can match it, but only for a browser that is also on the mic.
  Safari plays from `com.apple.WebKit.GPU`, so its family is `com.apple.WebKit`, which has
  no windows. `BrowserMeetingProbe.windowOwner(ofFamily:)` maps it to `com.apple.Safari`
  for window titles.
- **Detection logs, so a call that left no trace can be explained.** `start` writes the
  setting, the Accessibility grant and the Calendar permission. `apply()` logs every
  detector event at notice level before its guards, so a dropped call leaves a line. The
  mic holders and the call state (`active`, `candidate`, and `skipped=[Slack on mic, no
  output]` from `CallDetector.assess`) are written only when they change. Window titles are
  never logged (they can hold private text). Bundle ids and app names are public.
- **A call that starts during a meeting is dropped, then followed again.** A `.started`
  during a hand-started meeting (or with detection off) cannot be offered, and the detector
  would keep it as `active` and never fire again. The controller sets `droppedStart`,
  and once the meeting is over it calls `CallDetector.reset()`, so a call still on the mic
  is offered after the 3 s hold. **No call adoption:** a call found during a hand-started
  meeting is logged, never merged into it. The poll also resets the detector when detection
  is off, so turning it on again offers a call that is still on the mic.
- **A call is found once and then followed by its app's hold on the mic.** A browser
  call is *found* by a tab title, a calendar event or sound from the browser, but none
  survives a tab switch or a meeting that runs over; re-running detection every poll ended the
  recording 15 s into either and split one meeting into two notes. `CallDetector`
  keeps an active call going while any process of its family is on the mic
  (`holdsMic`).
- **Slack, WhatsApp and Telegram must also be playing audio to count**
  (`MeetingAppCatalog.voiceMessageApps`). A voice message holds the mic for as long
  as the user talks, so no start hold separates it from a call; what does is that a
  call plays the other side. Output is read only when one of these is on the mic, or a
  browser is (below).
- **The tap needs a private aggregate device.** That is Apple's only way to read a
  process tap. It is private (invisible to other apps), never becomes a default,
  and is destroyed in `stop()`. It is not the device juggling `Audio/CLAUDE.md`
  forbids. Do not "simplify" it into changing the default input or output.
- **Tap setup and teardown run on `SystemAudioTap`'s control queue**, never on the
  main actor: each call is an IPC round trip to `coreaudiod`. The control queue is
  not the IO queue, because destroying an IO proc waits for its block to return.
- **A stop can land while `MeetingSession.start` is still loading models.** Stop is
  on screen as soon as the session exists, so `start` and `runCallSide` check
  `isStopped` after every suspension and release what they opened; `cancel` is a no-op
  after `stop`, which may still be mixing. Without this the mic and tap stayed open with
  nothing to close them.
- **`start()` returns once the mic is up; the call side starts in a child task** (`runCallSide`,
  held in `callSetupTask`: the call transcriber, then the tap, then the playback poll).
  Core Audio can hold `AudioDeviceStart` of a process tap until the tapped app first
  plays sound (117 s on a Slack huddle, per the comment in `SystemAudioTap.start`). When
  `start` awaited the tap, the live notes and the call side waited behind it. So
  `SystemAudioTap.start` is two steps: `create` on the control queue (then `onSetUp`), and
  `AudioDeviceStart` on its own `startQueue`, so `stop()` never queues behind a start that
  waits. `stop()` stops a running tap and waits; for a pending tap it fires the teardown
  without waiting, then finishes the call stream (a stream that got no buffers is
  cancelled). The header follows `MeetingSession.callAudio`: "Starting call audio",
  "Waiting for sound from the call", "mic only" (`.unavailable`: no consent or macOS older
  than 14.2), and nothing once sound arrives. `capturesCallAudio` is true only after the
  tap start returned, so it is false for minutes while the tap is pending. Do not read it
  as a failure; use `callAudio == .unavailable`.
- **The permission hint needs three things:** the tap is `.waitingForSound`, 20 s have
  passed since the tap started with only exact silence, and a poll (every 5 s,
  `watchForPlayback`) saw the tapped app playing (`permissionHintDue`). A silent call alone
  proves nothing: a quiet call is silent, and so is a call app that has not played yet.
  For a tap on one app, "playing" means that app's family (prefix match, since Chrome and
  Zoom play from helpers). For a tap on all sound it means any app but ours
  (`tappedAppPlays`). Without the family match, Spotify playing while Slack is quiet would
  blame the permission. The hint asks for a look; it does not say the permission is denied.
- **The live feed takes the text of every window, not the confirmed track.**
  `MeetingAudioStream` adds `latestText` of each update to one cumulative string and passes
  that to `onConfirmed` (the name is older than the behavior). Dictation still reads
  `confirmedText`. The engine confirms a window only at confidence 0.80 with 10 s of
  context, and the text of a window it does not confirm is in neither track until
  `finish()`. A call heard at 0.34 to 0.87 showed no live text at all. The windows do not
  overlap, so their text in order is the transcript. The first line appears about 15 to
  25 s after speech starts (11 s chunk plus context). Updates that land after `stop()`
  starts are dropped, because the final text covers them. Each update logs its
  confirmed flag, word count and confidence, never its text.
- **The final transcript is aligned, not sliced by word count.** `stop()` returns
  text rebuilt from tokens, which differs from the live text here and there;
  `MeetingTranscript.seam` finds where the last taken words reappear. `ingest` drops a
  token that normalizes to nothing (a lone "." from a silent window) and ignores a late
  copy that is shorter than the words already taken. `ingest(final:from:atMs:)` settles the
  rest at stop: when the final text holds 10 or more words the live text never had
  (`missedWordsMinimum`), it re-cuts that speaker's segments from the final text. Each
  segment keeps its time and takes its share of the words by word count. A gap of fewer
  than 10 words is not recovered (a marked shortcut).
- **The glossary fixes each line as it is made.** `MeetingSession` copies
  `AppState.customVocabulary` ("Words to get right") into `MeetingTranscript.glossary` at
  start, and `ingest` applies it to each new line. A re-cut at stop applies it once to
  the whole final text and then slices that. So the live view, the saved transcript and
  both notes passes read the right names. The patterns are built once, when the glossary
  is set (`VocabularyPostProcessor.Compiled`): built per line, they held the main actor
  for seconds at stop on a long call. The seam reads the raw `takenWords`, so a fix
  cannot move it. A term added during a meeting applies from the next meeting. A
  two-word alias split across two live lines is missed (a marked shortcut). Reason:
  every speech model tested on 2026-12-03 misspelled the product name, and the notes
  model repeats what it reads.
- **Chrome and Zoom play from helper processes**, so taps and detection match bundle
  ids by prefix (`MeetingAppCatalog.family`). A web call whose tab has not played
  sound yet has no process object; the tap then falls back to a global tap that
  excludes us, and the live header says "Recording all sound on this Mac". A start by
  hand has no call app, so `MeetingSession` first looks for the app on the mic
  (`CallDetector.micHolderFamily`) and taps only that one. The process list is read once at start; a helper that appears later
  is not added (known gap).
- **Two extra transcribers, never the dictation one.** Push-to-talk keeps working
  during a meeting. Each stream loads Parakeet from disk once; `MeetingSession`
  refuses to start when the engine is not installed rather than download.
- **One consumer per stream.** Buffers go through an `AsyncStream`, not a `Task`
  per buffer, because per-buffer tasks reorder audio.
- **Audio is written to disk on purpose**, which is the exception to the
  dictation-path rule in the root `AGENTS.md`. Tracks stream to temp CAFs (an hour
  is too big for memory) and are mixed into one AAC file in
  `NoteAudioStore.directory`. Not synced, same as other note audio. The audio and the
  transcript stay on this Mac; the written notes (title and summary, which can name
  people, decisions and action items) sync like any other note unless the user turns
  sync off. A quit deletes
  the temporary tracks (`discardForTermination`), and launch removes any a crash
  left (`MeetingAudioRecorder.removeLeftovers`, skipping a folder written to in the
  last ten minutes).
- **The note is filed before the notes pass**, with a placeholder body, so a crash
  or a model timeout loses nothing. Transcript lives in `Note.transcript`, which
  `NoteWire` does not sync; only title and the Markdown notes body sync.
- **The second write changes the stored note; it does not write the filed copy back.**
  The pass runs for minutes. `stopNotes` calls `finalNotes` with `ownNotes: ""`, then
  `NotesStore.updateNote(noteID)` (through `notesStore(for:live:)`) sets only `body`,
  built by `MeetingNotesGenerator.passBody`. It reads the text under "## My notes" from
  the stored body at that moment (`ownNotesBlock(in:)`, the text after the last
  "\n\n## My notes\n", the split `finalBody` uses). So a rename, a pin or text typed
  under "My notes" during the pass stays, and a note deleted during the pass is not
  brought back. Before 1.5.1 the second write was `upsertNote` of the copy made at filing
  time, which undid all three. Known limit: text typed in the placeholder body outside the
  "My notes" block is replaced by the notes.
- **The model is never downloaded for this.** No assistant model: transcript and
  recording are saved and the body says how to get notes.
- **The notes pass (`MeetingController.stopNotes`).** Fewer than 30 spoken words
  (`MeetingNotesGenerator.minimumWords`, `hasEnoughSpeech`; a leading timestamp and the
  "You:" or "Others:" label do not count) files `shortTranscriptBody` at once and skips the
  model, because a 4B model invents content to fill the four sections. Otherwise the
  placeholder is filed, then `finalNotes` runs and returns an `Outcome`. `.failed` (no call
  answered, the model did not load, or a quit) files `notesFailedBody`. `.nothingClear` (a call
  answered, and every answer was "-") files `nothingClearBody`: "Nothing in the speech was clear
  enough to note." The note must never stay at "Writing notes...". Both carry the low-confidence
  warning, because poor speech is the usual reason for an empty result. A good `.notes` answer
  goes through `finalBody`: the warning (if any), the model notes, the footer "Written by the
  on-device model from speech recognition.", then "## My notes". **These strings are stored in
  `Note.body`, which syncs, and the transcript and recording do not.** So none says "this Mac" or
  names a button. The saved line reads "The transcript is saved on the Mac that recorded this
  meeting." and adds "and recording" only when the mix produced audio (`savedNotice(hasAudio:)`).
  `placeholderBody` (the no-model and empty-transcript states) still says "recording saved" and
  does not follow this rule yet. Its three strings are `MeetingNotesGenerator.writingNotice`,
  `noModelNotice` and `noSpeechNotice`. Confidence is a **warning, not a reason to skip notes**.
  `MeetingSession.meanConfidence` is the word-weighted mean over both streams, counting
  windows of 3 or more words (the silent tail of a stream decodes to a word or two and
  scores 1.0); below `lowConfidence` (0.78) the body opens with "The speech was hard to
  recognise. Check the transcript on the Mac that recorded this meeting before you rely on these notes." *shortcut: 0.78 is one cut
  from two samples (clean speech 0.94 to 0.99, the 2026-12-03 Slack test 0.73); calibrate on
  more meetings.* The prompts ask for 1 to 5 bullets, "- None" for Decisions and Action items
  unless the transcript states one, and never an invented owner (`- [ ] Name: task` only when
  a name is given). `finalNotes` itself does not apply the word gate; its caller does. The
  note card shows this body without Markdown marks and the editor shows the full transcript
  (`UI/CLAUDE.md`).
- **`MeetingNoteReader` reads a meeting note and never builds one.** It is pure and Foundation-only
  (`Meetings/MeetingNoteReader.swift`). A note has no stored kind, so it reads the two strings:
  `sections(of:)` splits the body at `NoteMarkdown.classify` headings, `turns(of:)` and
  `displayRows(of:)` split the transcript (a turn over 120 words splits at sentence ends, so one
  50,000-character turn does not hang a view), `state(of:inFlight:modelInstalled:)` says writing,
  interrupted, written, no model, too short, nothing clear, failed or no speech, with a low-confidence flag
  and a "recorded on another Mac" flag, `copyText(of:)` is the readable copy, and `progressLabel` is
  "part 2 of 5". Rules that hold for all of it. **It never hides a line**, and a line keeps its index.
  **Everything after the last "## My notes" heading is one verbatim block**, found by the rule
  `ownNotesBlock(in:)` uses (a blank line before the heading, another line after it), so the reader and the
  second write agree. Only "## Action items" counts and ticks. **An edit is line-exact**: `tick` changes one
  line, and only when the line holds the text the caller saw, and `replacingOwnNotes` changes only the
  text after the heading. A mismatch returns the body as it was. **The 1.5.0 notice strings are frozen**
  (`MeetingNotesGenerator`, `testTheFrozenStringsAreLiteral`): a notice matches only as a whole line at the
  start of the body (after the low-confidence warning), and the footer only as a whole line above
  "## My notes" or at the end. New wording gets a new constant and a new row in the reader's table. A
  placeholder body with a transcript and no pass running is *interrupted*. One with no transcript and no
  recording is *recorded on another Mac*: it never offers a write. `isMeetingNote` has three signals (the
  `.m4a`, a transcript that starts with a turn header, a frozen line in the body). A transcript time is
  when the words landed, 11 to 25 s after they were said, so a seek goes `seekLead` (15 s) earlier. *shortcut:
  15 is read from the notes above and not measured; the real-call check "play 10 lines" sets it.* A turn
  stamped within 2 s of the recording's end is the stop time and offers no seek, and so is a turn of more than
  120 words within 5 s of it. **The view does not seek on a click yet**: `MeetingNoteReader.timeClickSeeks` is
  false, so a time shows as plain text. Set it to true only with the "play 10 lines" result of the real call in the
  session record, and change `MeetingNoteViewTests.testTheTimeClickIsOffUntilTheRealCallPassesTheSeekBar` in the
  same change. `MeetingNoteReaderTests.testTheNoteFormatIsTheFrozenOneFiveZeroSet` locks the stored format.
- **The meeting view opens from `AppState.requestedMeetingID`** (`UI/Meetings/MeetingNoteView.swift`, see
  `UI/CLAUDE.md`). The ready banner, a meeting card in Notes, a row of the Meetings list and Edit on a meeting note set it, and
  `SettingsView` reads it once and clears it. `MeetingNoteReader.openableMeeting(id:in:)` returns a note only
  when it is stored, not deleted and a meeting note, so a missing or deleted id opens the list. The view adds
  no stored field.
- **"Write summary again" is `MeetingController.rewriteSummary(noteID:)`.** It returns nil and writes nothing when
  the note is gone, has no `Note.transcript`, has too few words (`hasEnoughSpeech`) or already has a pass
  running. A pass runs on the same serial `SummaryQueue` as `stopNotes`, so two passes never share the model,
  and calls `finalNotes(transcript:ownNotes: "")`. `.notes` is written through `NotesStore.updateNote`: the
  body is `passBody` with the "## My notes" block read at that moment and the low-confidence warning of the body it
  replaces. `.failed` and `.nothingClear` leave the body byte-identical (`updatedAt` too) and set one sentence in
  `summaryNotice[noteID]` (`rewriteFailedNotice`, `rewriteNothingClearNotice`). The next try clears it. `inFlightIDs`
  holds every note with a pass (`isWritingNotes` is true while any), and `summaryProgress[noteID]` holds the part
  the view names ("Writing summary, part 3 of 7", never past the total). *shortcut: the two sentences are the
  builder's wording in the style of the frozen notices, because the decision text gave none. Confirm them before
  release.* `MeetingRewriteSummaryTests` locks the refusals, the write, the byte-identical body and the order.
- **Echo:** on laptop speakers the mic hears the call. `MeetingTranscript.cleanedSegments`
  drops a mic line when a call line within 15 s carries 60% of its words.

## Not done yet

- Not run on a real Slack, Teams, Zoom or Meet call. The tap, the aggregate device
  and two concurrent Parakeet sessions are verified only by build and unit tests.
  Since 2026-12-03 the feature ships on stable, beta and dev with this still open.
- One owner test ran on 2026-12-03: a Slack huddle, Mac speakers, English only, audio
  capture permission granted. It found no live transcript, no auto-detection, no "Others"
  lines and poor notes. A diagnosis of that test traced these to: a live feed that read
  only the confirmed windows; a tap start that Core Audio holds until the app plays, which
  held the rest of `start` behind it; a dropped `.started` that nothing logged or retried,
  a browser that played sound but was not counted, and a narrow Meet title match; and notes
  written from a low-confidence transcript with no gate. The changes above address each of
  these. **None of them has run on a real call yet.** Why the huddle itself was not offered
  is not proven: the new `call watch` log line shows it (for example "Slack on mic, no
  output") on the next test.
- Action items are Markdown checkboxes in the note; there is no one-tap reminder.
- The meeting view's player, seek bar, speeds, VoiceOver labels, rewrite and click-on-time have not run on a real
  call or a real recording. The check "play 10 lines" (click ten timestamps and hear the words begin 11 to 25 s
  into the clip before the click lands) decides `seekLead` and `timeClickSeeks`. It is still open.
- Quitting mid-meeting asks first (`MeetingController.confirmQuit`): stop and save, quit
  without saving, or cancel. A crash still loses the meeting, rather than recovering it
  into a note.
- On a real call, still to confirm: whether starting the aggregate (which lists the
  default output as its clock) switches AirPods to the call profile, whether a
  denied audio-capture permission records silence instead of failing (the live header
  shows the permission hint only when the tap is silent for 20 s and the tapped app is
  playing), and whether a stop that lands while Core Audio holds a pending
  `AudioDeviceStart` really frees the tap (the design says yes; if the HAL serialises the
  destroy behind the start, the tap lives until the call app plays or the app quits, and
  the meeting still stops and saves).
- The two meeting streams each load their own Parakeet; sharing one `AsrModels`
  would save memory on 8 GB Macs. A mic engine rebuild leaves an unpadded gap in
  the "You" track, so the mix drifts after a route change.
- No diarization inside "Others" (FluidAudio's diarizer is vendored, not wired).

Tests: `CallDetectorTests`, `MeetingNoteReaderTests`, `MeetingTranscriptTests`, `MeetingNotesGeneratorTests` (in
`MeetingTranscriptTests.swift`), `MeetingNotesPolicyTests`, `MeetingCallSideTests`,
`MeetingAudioMixTests`, `MeetingAudioRecorderTests`, `MeetingRewriteSummaryTests`, `MeetingNoteViewTests`.
Snapshots: `pill-12-meeting-detected`, `pill-12b-meeting-notes-saved`, `meeting-live`, `meeting-view-*`.
