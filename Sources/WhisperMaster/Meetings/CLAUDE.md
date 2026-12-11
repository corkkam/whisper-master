# Meetings (`Sources/WhisperMaster/Meetings/`)

Meeting notes: notice a call, offer to take notes on the notch, record both
sides, show a live transcript, and file a `Note` with the summary, the local
transcript and the recording. Open on every channel (stable, beta and dev) since
2026-12-03, by owner decision (`FeatureFlags.meetingNotesAvailable`). It is visible
by default: the notch offer, the Meetings page, the Today page and the tray item
all start it.

## Flow

`MeetingController` (on `AppState.meetings`, started once a user is signed in: meeting notes are the account's, `AccountFeature.assistant`) polls every 2 s:
`AudioOutputActivity.runningInputBundleIDs()` -> `BrowserMeetingProbe` for browsers,
`CallWindowProbe` for native call apps -> `CallDetector` (pure, debounced) -> `prompt` -> `NotchMeetingPromptBanner`.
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
- **A Chromium browser says which tab holds the mic, and that tab decides** (2026-12-07,
  the signal Wispr Flow uses). Chrome, Edge and Brave name a recording tab
  "<title> - Microphone recording" (also "Camera and microphone recording"), on the tab
  strip and on the window title. `BrowserMeetingProbe.micTabs` reads those names and
  `MeetingAppCatalog.tabState` splits them; the result is `CallEvidence.micTabTitles`.
  When a browser has a marked tab, `CallDetector.assess` reads only that tab: a meeting
  title is a call even behind another tab; a calendar meeting
  that is running makes any marked tab a call; a voice page (`voicePageTitles`: ChatGPT,
  Google Docs voice typing, a mic test, matched as a whole first or last title segment) is
  otherwise never a call, whatever plays; any other page still needs `playsAlone`. With no marked
  tab (Safari, Firefox, Arc, a browser not in English, no Accessibility grant) the window
  titles decide as before. **The probe reads the browser's own tab strip and stops at a
  web area. It never sets `AXManualAccessibility`**: that write changes another app and is
  the owner's call (`Input/SelectionReader.swift`). Wispr Flow reads the Meet page (a
  "Leave" click, lobby or joined); how is not documented, and Anarlog reads call UIs
  without setting the flag. So a Meet lobby is still offered as a call. *Not run on a real browser yet: the tab strip shape
  (`AXTabGroup` holding `AXRadioButton`) is from Chrome's known layout and is unverified
  here. The `call watch` line now ends with `tabs=N micTabs=M`, which shows it on the
  first real call.* Browsers are not read at all while a call is being followed.
- **A detected call ending does not stop the meeting at once.** After `endHold` (15 s off
  the mic) the notch shows "Call ended · Saving the notes shortly" with Keep recording and
  a stop button (`NotchMeetingStoppingBanner`, `stoppingCall`), and the poll stops the
  meeting `stopCountdown` (20 s) later. The same app back on the mic in that time cancels
  the stop (`.started` with the session's family), so a dropped connection or a quick
  rejoin stays one note. Keep recording cancels it too, and the meeting then runs until
  stopped by hand. The clock is held while the band cannot show (`holdBannerClocks`), and
  no seconds are drawn. A sign-out clears a pending stop. A rejoin after the note is
  filed is still a second note.
- **The calendar title is taken from an event that is running or starts within 5 min**
  (`calendarLead`), so a call joined early gets its title. An event that has not
  started is a title only (`CallEvidence.calendarStartsLater`): it is not evidence that a
  browser on the mic is a call.
- **`showsPrompt`, `showsStopping` and `showsReady` read the observed property before the
  clock.** `promptAt`, `stoppingAt` and `readyAt` are `@ObservationIgnored`. A guard that
  met a nil clock first returned before reading `prompt`, so the idle notch tracked nothing
  and never redrew: the offer was raised and logged, and nothing appeared (found on a real
  Slack huddle, 2026-12-11).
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
- **A native call app's own window says whether a call is joined** (2026-12-11, the
  signal Wispr Flow and Anarlog use). `CallWindowProbe.inCall` walks the windows of Zoom,
  Teams, Slack and Webex (`MeetingAppCatalog.callUIFamilies`) for a control only a joined
  call shows (`isCallControl`): Zoom's `zm.meeting.window.main` or Leave / End meeting,
  Teams' "Meeting controls" toolbar or Hang up, Slack's Leave / End huddle, Webex's
  `callControl_end`. Rules from Anarlog (MIT), English labels, read-only, nothing set on the
  other app. One `AXUIElementCopyMultipleAttributeValues` per element, breadth first, 3000
  elements and 1.5 s per read, then "unknown". The answer is three-way
  (`CallEvidence.inCall`: true, false, absent) and **only `true` is evidence on its own**:
  it makes a Slack huddle a call with no sound, and keeps a followed call going while its
  app is off the mic (muted). `false` counts only after `true` was seen for that call
  (`CallDetector.callShown`): then the call ends `leftHold` (3 s) after its controls go,
  not `endHold` (15 s). In another language nothing matches, so `false` there proves
  nothing and the old rules decide. The read happens only where it changes the answer
  (`MeetingController.readCallWindows`): each listed app on the mic before a call is
  followed, and the followed app while it is off the mic; never an ignored app. So a call
  offered in the lobby and joined later is not `callShown`, and an app that keeps the mic
  after Leave is still followed (not read while on the mic). The `call watch` line ends
  with `window=[Zoom=in call]`. *Run on a real Slack huddle on 2026-12-11 (offer in 4 s with nobody talking, ended 4 s
  after Leave). Zoom, Teams and Webex are not run: their labels are Anarlog's.*
- **Slack, WhatsApp and Telegram must also be playing audio to count**
  (`MeetingAppCatalog.voiceMessageApps`), unless the call window shows a huddle (above). A voice message holds the mic for as long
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
  does not follow this rule yet. Confidence is a **warning, not a reason to skip notes**.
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

Tests: `CallDetectorTests` (with `MicTabTests`, `CallWindowTests` and `MeetingStopCountdownTests` in the same file), `MeetingTranscriptTests`, `MeetingNotesGeneratorTests` (in
`MeetingTranscriptTests.swift`), `MeetingNotesPolicyTests`, `MeetingCallSideTests`,
`MeetingAudioMixTests`, `MeetingAudioRecorderTests`. Snapshots: `pill-12-meeting-detected`,
`pill-12b-meeting-notes-saved`, `pill-12c-meeting-call-ended`, `meeting-live`.
