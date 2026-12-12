import AppKit
import ApplicationServices
@preconcurrency import AVFoundation
import FluidAudio
import Foundation

@MainActor
final class DictationViewModel {
    let state: AppState

    private let microphoneCapture: MicrophoneCaptureService
    private let permissionsManager: PermissionsManager
    private let hotkeyUpdater: (HotkeyManager.HotkeyOption) -> Void
    /// Clears any half-finished press/tap gesture on the live monitor. Called
    /// whenever a session ends, so a hands-free latch established by a double-tap
    /// can never outlive the recording it was latching (a session stopped from the
    /// tray would otherwise leave the next single tap reading as a "stop").
    /// Settable by the App layer; no-op for headless construction.
    var hotkeyGestureReset: () -> Void = {}
    /// Runs on each `phase` or latch change (`AppState.captureInputsChanged`). `AppDelegate` sets it once,
    /// through here, because only the view model writes `AppState`.
    var captureInputsChanged: (() -> Void)? {
        get { state.captureInputsChanged }
        set { state.captureInputsChanged = newValue }
    }
    /// Esc came while the key was held, but the key's release reached the main queue first and
    /// stopped the capture. The stop in flight then files its words to the slot and types nothing.
    private(set) var escapeAfterStop = false
    /// The Coding page is on screen and the app is in front, so a Crew task that you typed needs no
    /// notch card, chime or voice at its end: the Stage already says so (`CrewTellMe.route`). Read
    /// when the result lands. `AppDelegate` sets it. A bare model, as in a test, is never watching.
    var crewConsoleWatching: () -> Bool = { false }
    private let transcriber: any LocalStreamingTranscriber
    private let textInjector: TextInjector
    private(set) var pendingAppendTasks: [UUID: Task<Void, Never>] = [:]
    /// Raised by each cancel from the bar (`cancelCapture`). The buffer closure that
    /// `startRecording` hands the microphone keeps the value it started with, and
    /// `enqueueAudioBuffer` drops a buffer that carries another one, so a buffer still in
    /// flight after a cancel never reaches the next session. Not the phase: the microphone
    /// starts while the phase is still `.preparingModels`.
    private(set) var captureGeneration = 0
    /// The engine's cancel while it runs after a cancel. The next start waits for it before
    /// `transcriber.start` (`startEngine`): `FluidAudioStreamingTranscriber.cancel()` swaps in
    /// a fresh manager after a second await, so a start inside it started the old manager and
    /// the next dictation lost its words (`CancelCaptureTests`).
    private(set) var cancelTask: Task<Void, Never>?
    private var preparationTask: Task<Void, Never>?
    /// The paste in flight, if any. The next `pasteViaClipboard` awaits it before it takes its
    /// snapshot, or it would save the first transcript as "the user's clipboard".
    private var pendingPaste: Task<Void, Never>?
    /// This session's audio, kept in memory in case the capture turns into a spoken
    /// note — a note the user made by voice keeps the recording, so they can hear
    /// what they actually said rather than trusting the transcript alone.
    ///
    /// It runs for **every** session rather than only for chord-armed ones, and that
    /// is deliberate: the chord can arm a session that is already in flight (fn
    /// pressed a hair before control — see the chord notes in `CLAUDE.md`), so
    /// starting the writer at arm time would clip the opening word off exactly the
    /// notes people dictate fastest. The cost is a mono int16 downmix per buffer,
    /// which is nothing beside Parakeet, and the samples are dropped at the end of
    /// any session that didn't become a note.
    private(set) var noteAudioWriter: SessionAudioWriter?
    /// Ceiling on collected note audio (5 min at capture rate ≈ 10 MB). A latched
    /// hands-free session has no natural end, so this is what stops an idle latch
    /// from growing the heap all afternoon.
    private static let noteAudioMaxMs = 5 * 60 * 1000
    private let releaseTailNanoseconds: UInt64 = 80_000_000
    /// When the current recording actually started capturing, for the analytics
    /// duration bucket. `nil` between sessions.
    private(set) var recordingStartedAt: Date?
    /// What the person asked of the session while it was still starting: an end, a
    /// hands-free latch. The start Task reads it after each await. Reset by every
    /// start and when the start Task ends (`SessionIntent`).
    private(set) var sessionIntent = SessionIntent()
    /// True when the command chord (fn + control) armed the current session — its
    /// finished transcript goes to the assistant instead of being typed.
    /// Consumed (and reset) at stop, and mirrored into `state.commandCaptureArmed`
    /// for the notch. Unlike the day-query arm this can be set *mid-session*: the
    /// chord shares a key with the push-to-talk, so pressing fn a hair before
    /// control has already started an ordinary recording — re-labelling it keeps
    /// every frame of audio instead of restarting the capture.
    private var commandArmed = false
    /// True when the chord is what *started* the running session (nothing else was
    /// holding it open), so breaking the chord is what should stop it. False when
    /// the chord merely re-labelled a session the push-to-talk key owns — there,
    /// letting go of control must not cut the recording short. Mirrored into
    /// `state.heldKeyOwnsCapture`, which hides the x. Settable so a test can press without a mic.
    var commandChordOwnsSession = false {
        didSet { state.heldKeyOwnsCapture = commandChordOwnsSession || agentKeyOwnsSession }
    }
    /// True when a signed-out press of the chord (or the agent key) landed on a
    /// session the push-to-talk key already opened. The words are held, never typed:
    /// the press said "assistant", and the assistant is behind sign-in
    /// (`AccountFeature.assistant`). Consumed at stop; cleared with every other arm.
    private(set) var holdWordsForSignIn = false
    /// The front app's selection, read off the main actor from the chord press, and
    /// whether that press must keep the capture off the endpoint. Taken at stop with
    /// the arm, so neither can reach the next session. Settable so a test can give it
    /// a reader with no Accessibility behind it.
    var selectionCapture = SelectionCapture()
    /// The app in front at a chord press. Settable so a test can press in a password
    /// manager without one installed.
    var frontAppAtPress: @MainActor () -> SelectionReader.FrontApp? = SelectionReader.FrontApp.current
    /// True when the agent key armed the current session — its finished transcript
    /// goes to a coding agent instead of being typed. Consumed (and reset) at stop,
    /// and mirrored into `state.agentCaptureArmed` for the notch.
    private var agentArmed = false
    /// True when the agent key is what *started* the running session, so its release
    /// is what should stop it. False when it only re-labelled a session the
    /// push-to-talk key owns. Mirrored like `commandChordOwnsSession`.
    var agentKeyOwnsSession = false {
        didSet { state.heldKeyOwnsCapture = commandChordOwnsSession || agentKeyOwnsSession }
    }
    /// When the agent key went down, so its release can tell a tap from a hold.
    private var agentKeyDownAt: Date?
    /// Whether an agent band was on screen at the press — a tap then means
    /// "dismiss", not "open the list".
    private var agentGlanceWasOpenAtKeyDown = false
    /// Drives gentle "you haven't used me in a while" reminders in the notch.
    private lazy var reminderScheduler = ReminderScheduler(state: state)
    /// Owns the optional on-device cleanup model: background download, progress
    /// (Settings only), and the one-shot ready banner. Dormant unless opted in.
    private lazy var cleanupModelManager = CleanupModelManager(state: state)
    /// Owns the **assistant** model — a different model, fetched on first use of
    /// the chord rather than on a toggle. See `AssistantModelManager`.
    private lazy var assistantModelManager = AssistantModelManager(state: state)
    /// Reads assistant answers aloud. Created on the **first answer that wants
    /// speaking**, never at launch — an `AVSpeechSynthesizer` should not exist for a
    /// user who turned this off, nor under `swift test` / the headless snapshot
    /// renderer, both of which construct an `AppState`. `reconcileSpeech` therefore
    /// checks for nil rather than touching the property, which would defeat the point.
    private var answerSpeaker: AnswerSpeaker?
    /// Watches pasted text for the user's fix-ups and grows the vocabulary.
    private let correctionLearner = CorrectionLearner()
    /// Holds the user's music while we listen or talk, and hands it back after.
    /// Inert until `update` is called with a busy state, so `swift test` and the
    /// headless snapshot renderer never look at Core Audio or press a key.
    private let mediaPauser = MediaPauser()
    /// The in-flight background polish for the last dictation (qwen cleanup +
    /// in-place refine). Cancelled when a new recording starts so a stale refine
    /// never edits the next session's field.
    private var refinementTask: Task<Void, Never>?
    /// The assistant loop while it runs, held so Escape can stop it
    /// (`handleAssistantEscape`).
    private var commandAgentTask: Task<CommandAgentService.Run, Never>?
    /// The last answered command, offered to the next chord capture for a short while.
    /// Memory only; sign-out clears it.
    let followUps = FollowUpWindow()
    /// Merge accumulator for confirmed streaming chunks. Kept unfiltered so
    /// `TranscriptMerger`'s overlap detection always compares raw engine text
    /// against raw engine text; only what goes into `state` is filler-filtered.
    private(set) var rawConfirmedTranscript = ""
    /// Latest full volatile track from the engine (the current sliding window),
    /// kept so a failed/empty engine finish can still deliver what streaming
    /// produced. The full window — not the truncated live-pill remainder.
    private(set) var rawVolatileTranscript = ""
    /// The engine's newest hypothesis for the current window — the tail shown
    /// after `rawConfirmedTranscript`.
    private var latestHypothesis = ""
    /// Smooths the raw per-buffer mic level (fast attack, slow decay) so the
    /// notch wave breathes instead of snapping to zero between words.
    private var levelEnvelope = LevelEnvelope()
    /// Reads the same raw level as the line above, before it is smoothed, and notices a
    /// microphone that sends only silence (`SilenceWatch`). Held per session: reset at
    /// start, read and reset at stop, reset by `teardownSession`.
    private var silenceWatch = SilenceWatch()
    /// Auto-clears a lingering `.failed` phase back to `.idle` so a failure
    /// message doesn't sit in the notch forever.
    private var failedResetTask: Task<Void, Never>?
    /// Setup closed before the speech files were ready, so the Ready notice goes
    /// up once they are (`armReadyNotice`).
    private var readyNoticeArmed = false
    private var readyNoticeHold = ReadyNoticeHold()

    init(
        state: AppState,
        microphoneCapture: MicrophoneCaptureService,
        permissionsManager: PermissionsManager,
        hotkeyUpdater: @escaping (HotkeyManager.HotkeyOption) -> Void = { _ in },
        transcriber: any LocalStreamingTranscriber,
        textInjector: TextInjector
    ) {
        self.state = state
        self.microphoneCapture = microphoneCapture
        self.permissionsManager = permissionsManager
        self.hotkeyUpdater = hotkeyUpdater
        self.transcriber = transcriber
        self.textInjector = textInjector
        // The Desk's answer to a hand-off is read out like any assistant answer.
        state.agents.onDeskReply = { [weak self] raw in self?.speakDeskReply(raw) }
        // A Crew run's final text always goes to the log. The notch and the voice follow `CrewTellMe`: a task
        // that you spoke answers aloud, and a task that you typed does what Tell me says.
        state.agents.crewRuns.onResult = { [weak self] task, text, from, spoken in
            guard let self else { return }
            let route = CrewTellMe.route(
                spoken: spoken, pref: self.state.agents.crewConsole.tellMe, watching: self.crewConsoleWatching())
            self.presentAnswer(question: task, answer: text, provenance: from,
                               showOnNotch: route.notch, speak: route.voice)
        }
        // A refusal of a notch Approve, and a click on a face, always show and never speak.
        state.agents.crewRuns.onNotice = { [weak self] task, text, from in
            self?.presentAnswer(question: task, answer: text, provenance: from, speak: false)
        }
    }

    /// Read out the opening sentence of the Desk's reply, the band's own headline.
    private func speakDeskReply(_ raw: String) {
        guard let headline = AgentReplyDocument.parse(raw).split().headline
            ?? AgentReplyLine.compact(raw) else { return }
        speakAnswer(headline: headline, detail: nil)
    }

    convenience init() {
        self.init(hotkeyUpdater: { _ in })
    }

    convenience init(
        hotkeyUpdater: @escaping (HotkeyManager.HotkeyOption) -> Void
    ) {
        self.init(
            state: AppState(),
            microphoneCapture: MicrophoneCaptureService(),
            permissionsManager: PermissionsManager(),
            hotkeyUpdater: hotkeyUpdater,
            transcriber: FluidAudioStreamingTranscriber(),
            textInjector: TextInjector()
        )
    }

    /// Consulted on each refresh tick to decide whether to drop a gentle
    /// reminder into the notch. Cheap; a no-op unless idle and due.
    func evaluateReminders() {
        reminderScheduler.tick()
    }

    /// Give the user's music back once the exchange is over — and cover the two
    /// entrances `startRecording` doesn't own (a session started by the remote
    /// server, an answer spoken from the Today card). Driven by the same 0.5 s tick
    /// as the tray, so the release is one condition evaluated in one place rather
    /// than a call at each of the finalize's four exits.
    func reconcileMediaPlayback() {
        mediaPauser.update(
            enabled: state.pauseMediaWhileListening, busy: state.holdsMediaPlayback)
    }

    /// The app is quitting. Anything we paused is released now — a Mac left with
    /// silent speakers by an app that is no longer running is not debuggable.
    func releaseHeldMedia() {
        mediaPauser.releaseForTermination()
    }

    func startRecording(command: Bool = false) {
        // Whatever agent band was lingering — a pinned reply, an open glance — a
        // new recording outranks it, and letting it pop back up mid- or
        // post-dictation is the "shows during normal dictation" bug.
        state.agents.closeGlance()
        guard state.canStart else { return }
        sessionIntent = SessionIntent()
        // Get the speakers out of the microphone's way from the key press itself,
        // rather than waiting for the 0.5 s tick below to notice: the first words are
        // spoken immediately, and they are the ones a podcast would be mixed into.
        // The Core Audio look-up behind this runs off the main actor, so it costs the
        // start path nothing.
        mediaPauser.update(enabled: state.pauseMediaWhileListening, busy: true)
        // Every session begins as a normal dictation unless the command chord armed
        // it — reset here so a stale arm can't leak into the next one.
        setCommandArmed(command)
        _ = selectionCapture.take()
        // A session starts held-open by the key; a double-tap can latch it later.
        state.handsFreeActive = false

        // Open a diagnostics session at the true key-press instant (this runs
        // synchronously from the hotkey handler). No-op unless a DIAGNOSTICS build.
        Diagnostics.shared.begin(context: makeDiagnosticsContext())

        // A reminder showing now would be replaced by the live indicator anyway.
        reminderScheduler.clear()
        // Reaching for the key *is* the barge-in: an answer still being read aloud is
        // cut off here, before the mic comes up, so we never transcribe our own voice.
        answerSpeaker?.stop()
        // A new dictation supersedes any correction watch or pending polish on
        // the previous one.
        correctionLearner.cancel()
        refinementTask?.cancel()
        // Any pending "nowhere to paste" hint, success beat, polish result, or
        // failure message is stale once a new session starts.
        state.undeliveredTranscriptAt = nil
        state.undeliveredText = nil
        state.deliveredAt = nil
        state.failedAt = nil
        state.isPolishing = false
        state.commandAgentRunning = false
        state.polishedText = nil
        state.polishedAt = nil
        failedResetTask?.cancel()
        levelEnvelope.reset()
        silenceWatch = SilenceWatch()
        state.silentInputName = nil
        state.undeliveredNeedsAccessibility = false
        state.undeliveredTitle = nil
        // The Cancelled band goes when the next dictation starts. The words stay in the slot for
        // 10 minutes (`cancelCapture`).
        state.cancelledAt = nil
        // "Cancelled" and "Heard nothing" are news about the last press. Hidden by this one, the
        // hold rule would show them after this paste.
        if state.commandConfirmationTarget == .none {
            state.commandConfirmation = nil
            state.commandConfirmationAt = nil
        }
        // Start collecting this session's audio, in case it turns into a spoken note
        // (see `noteAudioWriter`).
        noteAudioWriter = SessionAudioWriter()

        // If the Apple Intelligence pass is opted in, warm it while the user talks
        // so the post-dictation formatting is hot instead of a cold start. The
        // default deterministic formatter's prewarm is a no-op.
        Task { await TextFormatterProvider.shared.current().prewarm() }

        state.phase = .preparingModels
        state.audioLevel = 0
        state.resetTranscript()
        rawConfirmedTranscript = ""
        rawVolatileTranscript = ""
        latestHypothesis = ""
        state.statusMessage = "Getting voice engine ready..."

        Task {
            // The press that opened this start is spent whichever way the Task ends.
            defer { sessionIntent = SessionIntent() }
            do {
                let micAllowed = await microphoneCapture.ensurePermission()
                guard micAllowed else {
                    throw MicrophoneCaptureService.CaptureError.permissionDenied
                }
                if await abortStartIfEndRequested() { return }

                try await prepareSelectedEngineIfNeeded()
                if await abortStartIfEndRequested() { return }

                state.download = nil
                state.statusMessage = "Voice engine ready. Starting microphone..."

                try await startEngine()
                Diagnostics.shared.mark(.engineStarted)
                // The last await before the capture comes up: nothing below suspends.
                if await abortStartIfEndRequested() { return }

                // If the audio route changes mid-recording and the capture graph
                // can't be rebuilt on the new devices, end the session honestly
                // rather than keeping a "recording" state fed by nothing.
                microphoneCapture.onCaptureLost = { [weak self] in
                    Task { @MainActor in
                        guard let self, self.state.canStop else { return }
                        await self.handleFailure(MicrophoneCaptureService.CaptureError.captureInterrupted)
                    }
                }

                // A buffer from before a cancel carries the old value and is dropped.
                let generation = captureGeneration
                try microphoneCapture.start(
                    bufferHandler: { [weak self] buffer in
                        guard let self else { return }
                        Task { @MainActor in
                            self.enqueueAudioBuffer(buffer, generation: generation)
                        }
                    },
                    levelHandler: { [weak self] level in
                        Task { @MainActor in
                            guard let self else { return }
                            // The raw level goes to the watch first; the envelope is
                            // only for the orb. An unmeasured buffer is 0 to the orb.
                            self.observeSilence(level)
                            self.state.audioLevel = self.levelEnvelope.step(target: level ?? 0)
                        }
                    }
                )
                Diagnostics.shared.mark(.micStarted)
                Diagnostics.shared.noteInputDevice(
                    name: AudioInputDevices.currentInputName(),
                    isBluetooth: state.bluetoothInputActive)

                recordingStartedAt = Date()
                state.phase = .recording
                state.statusMessage = "Recording with \(state.selectedEngine.displayName)..."
                if sessionIntent.handsFreeRequested { latchHandsFree() }
                Feedback.start(soundEnabled: state.soundEnabled)
            } catch {
                await handleFailure(error)
            }
        }
    }

    func stopRecording() {
        guard state.canStop else { return }

        // Capture session length now, at the user's stop, before the async
        // finalize work; cleared so a cancelled/failed run can't reuse it.
        let sessionDuration = recordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        // What the microphone was doing, read now and cleared: the buffers of the release
        // tail must not move it, and the label must not outlive the key. Only an empty
        // transcript reads it (`showEmptyEndNotice`).
        let silence = silenceWatch
        let silentName = state.silentInputName
        silenceWatch = SilenceWatch()
        state.silentInputName = nil
        // A trace is timestamped when the user *started speaking*, not when the
        // finalize happened to finish — otherwise a slow decode files the row minutes
        // after the words, and the list stops reading in the order things were said.
        let sessionStartedAt = recordingStartedAt ?? Date()
        recordingStartedAt = nil
        // Which account these words belong to, captured *here* rather than at the
        // end of the finalize below: usage is per-account and the loaded account is
        // repointed by the 0.5 s auth reconcile, so a sign-in/out during the
        // finalize would otherwise file this session under whoever happens to be
        // signed in when it finishes.
        let sessionOwner = state.usageStore.currentUserID
        // Consume the command arm now (synchronously, at the user's stop) so it
        // can't linger; the async finalize below reads this captured copy.
        let commandMode = commandArmed
        let holdForSignIn = holdWordsForSignIn
        holdWordsForSignIn = false
        // One hand-over, so a press after this stop cannot change any of it: the read,
        // the only app a draft may type into, and whether the capture stays local.
        let pressSession = selectionCapture.take()
        let keyDownApp = pressSession.frontApp
        let pressStaysLocal = pressSession.staysLocal
        let selectionRead = pressSession.read
        setCommandArmed(false)
        commandChordOwnsSession = false
        // Same consume-at-stop rule as the assistant arm above: read it here, at the
        // user's stop, so it can't linger into the next session.
        let agentMode = agentArmed
        setAgentArmed(false)
        agentKeyOwnsSession = false
        // However this stop arrived (key release, double-tap, tray, failure), the
        // gesture that latched the session is finished with it.
        state.handsFreeActive = false
        hotkeyGestureReset()

        escapeAfterStop = false
        state.phase = .stopping
        state.audioLevel = 0
        levelEnvelope.reset()
        state.statusMessage = "Catching final words..."
        Feedback.stop(soundEnabled: state.soundEnabled)
        Diagnostics.shared.mark(.stopRequested)

        Task {
            // Whatever this session turned out to be, its audio is dead weight once
            // the finalize is done: a note that wanted it has already consumed the
            // writer (`takeNoteAudio` nils it out), so anything still here belongs to
            // a dictation that was typed, answered, or failed. `defer` rather than a
            // line per exit — the block below returns from four different places, and
            // the one that got missed would hold ~10 MB until the next dictation.
            defer { noteAudioWriter = nil }
            do {
                try? await Task.sleep(nanoseconds: releaseTailNanoseconds)
                microphoneCapture.stop()
                await drainPendingAudioBuffers()
                state.statusMessage = "Finalizing local transcript..."
                Diagnostics.shared.mark(.finalizeStart)
                var rawFinal: String
                var usedSalvage = false
                do {
                    rawFinal = try await transcriber.stop()
                } catch {
                    // The final decode failed after real speech already
                    // streamed through. Recreate the engine session, then fall
                    // back to the streamed text rather than losing the words.
                    await transcriber.cancel()
                    rawFinal = ""
                }
                if rawFinal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    rawFinal = salvagedStreamingTranscript()
                    usedSalvage = true
                }
                Diagnostics.shared.noteRawAsr(rawFinal)
                // The user-facing trace of the same chain the diagnostics build
                // records. Two instruments on purpose — see `DictationTraceBuilder`.
                var traceBuilder = DictationTraceBuilder(
                    engine: state.selectedEngine,
                    raw: rawFinal,
                    usedSalvage: usedSalvage,
                    startedAt: sessionStartedAt,
                    duration: sessionDuration)
                // Repair spaces the ASR dropped at pause/segment boundaries
                // ("right?The" → "right? The") before the rest of the pipeline.
                let spaced = TranscriptSpacingRepair.repair(rawFinal)
                Diagnostics.shared.noteStage(.spacing, text: spaced)
                traceBuilder.stage("Spacing repair", spaced)
                // Collapse spoken number self-corrections ("twenty no thirty" →
                // "thirty") before ITN, so the survivor is what gets formatted.
                let (corrected, selfCorrectionFixes) = SelfCorrectionCollapser.collapseCounting(spaced)
                Diagnostics.shared.noteStage(.selfCorrection, text: corrected)
                traceBuilder.stage("Self-corrections", corrected,
                                   note: DictationTraceBuilder.fixNote(selfCorrectionFixes, "collapsed"))
                let formatted = await formatFinalTranscript(corrected)
                Diagnostics.shared.noteStage(.itn, text: formatted)
                traceBuilder.stage("Numbers & formatting", formatted)
                // May leave the text empty (a recording that was only "hmm" /
                // a silence hallucination) — the guard below then skips
                // history and injection entirely.
                let (deFillered, fillerFixes): (String, Int) = state.removeFillerWordsEnabled
                    ? FillerWordFilter.cleanCounting(formatted)
                    : (formatted, 0)
                Diagnostics.shared.noteStage(.filler, text: deFillered)
                if state.removeFillerWordsEnabled {
                    traceBuilder.stage("Filler words", deFillered,
                                       note: DictationTraceBuilder.fixNote(fillerFixes, "removed"))
                } else {
                    traceBuilder.skipped("Filler words", why: "Switched off in Settings.")
                }
                // Apply the glossary as a safe text replacement (casing + known
                // mishearings) — the substitute for FluidAudio's transcript-
                // corrupting streaming rescorer.
                let (cleaned, dictionaryFixes) = VocabularyPostProcessor.applyCounting(
                    deFillered, glossary: state.customVocabulary)
                Diagnostics.shared.noteStage(.vocab, text: cleaned)
                if state.customVocabulary.isEmpty {
                    traceBuilder.skipped("Your vocabulary", why: "No terms added yet.")
                } else {
                    traceBuilder.stage("Your vocabulary", cleaned,
                                       note: DictationTraceBuilder.fixNote(dictionaryFixes, "matched term"))
                }
                Diagnostics.shared.noteASR(
                    confirmedChars: rawConfirmedTranscript.count,
                    volatileChars: rawVolatileTranscript.count,
                    usedSalvage: usedSalvage)
                // Paste the deterministic cleanup *instantly* — dictation never
                // waits on the LLM. The optional on-device qwen polish then runs
                // in the background and refines this text in place a beat later
                // (see scheduleRefinement), so the field ends up as clean as if
                // we'd waited, but the user never did.
                // The Esc the tap took lost the race to the key's release (`cancelCapture`). It
                // still means cancel: the words go to the slot, as any cancel sends them.
                if escapeAfterStop {
                    escapeAfterStop = false
                    state.phase = .idle
                    reconcileMediaPlayback()
                    state.resetTranscript()
                    state.statusMessage = "Session cancelled."
                    Analytics.shared.send(.dictationDiscarded(reason: .cancelled))
                    Diagnostics.shared.finish(pasteOutcome: "cancelled", finalText: "")
                    holdCancelled(cleaned)
                    return
                }
                state.phase = .idle
                state.transcript.finalText = cleaned
                let fixes = FixCounts(
                    wordsCorrected: selfCorrectionFixes + fillerFixes,
                    dictionary: dictionaryFixes)
                // Was this the assistant? Only when the user *held the chord* for
                // this session — the words are then a question or an instruction,
                // never text, so the paste is *suppressed* below.
                //
                // Nothing below the chord may re-open this branch. An unarmed
                // dictation is never inspected for trigger phrases or question
                // shapes: "remind me to call mom" typed into a chat window stays
                // typed, and so does "what's my schedule for the sprint?". Inferring
                // intent from words means eating a transcript whenever the guess is
                // wrong, and no keyword list is good enough to earn that.
                var assistantHandled = false
                // What the assistant tabs of the Traces surface need and cannot
                // recover afterwards: the words as the engine heard them, and the
                // chain that turned those into what the assistant was handed.
                let spoken = SpokenCapture(
                    heard: rawFinal, asked: cleaned, stages: traceBuilder.stages)
                if agentMode, !cleaned.isEmpty {
                    // The agent key wins over the assistant chord when both are
                    // somehow armed: it is the more specific instruction, and it
                    // names a destination rather than a kind of handling.
                    assistantHandled = await routeAgentCapture(cleaned, spoken: spoken)
                } else if holdForSignIn, !cleaned.isEmpty {
                    assistantHandled = holdWordsUntilSignedIn(cleaned, spoken: spoken)
                } else if commandMode, !cleaned.isEmpty {
                    assistantHandled = await routeCommandCapture(
                        cleaned, spoken: spoken, selectionRead: selectionRead,
                        keyDownApp: keyDownApp, pressStaysLocal: pressStaysLocal)
                }
                // The frontmost app is the one about to receive the paste — or, for
                // an assistant capture, the one the user was speaking from. We don't
                // steal focus, so it's still the user's target app. Taken once here
                // and shared, so the usage record and the trace below describe the
                // same instant instead of two re-queries.
                let front = NSWorkspace.shared.frontmostApplication
                // One call chooses this session's exit *and* folds it into the
                // durable usage stats, because they are one decision: a capture the
                // assistant took and one that produced nothing are both real minutes
                // of speaking, and omitting them makes the WPM gauge, lifetime words
                // and the streak read low. The kind that was recorded is the branch
                // taken below, so no exit can be reached without being accounted for
                // — a line per exit is exactly what was missed before.
                let kind = SessionAccounting(
                    store: state.usageStore,
                    appName: front?.localizedName ?? "",
                    appBundleID: front?.bundleIdentifier ?? "",
                    engineRawValue: state.selectedEngine.rawValue
                ).account(
                    transcript: cleaned,
                    assistantHandled: assistantHandled,
                    duration: sessionDuration,
                    fixes: fixes,
                    owner: sessionOwner)
                switch kind {
                case .empty:
                    // Nothing to paste (only "hmm" / a silence hallucination) — the
                    // session still counted above, since a miss is worth inspecting.
                    Diagnostics.shared.finish(pasteOutcome: "empty", finalText: "")
                    state.statusMessage = "Finished local transcription."
                    showEmptyEndNotice(
                        silence: silence, inputName: silentName, sessionDuration: sessionDuration)
                    return
                case .assistant:
                    reminderScheduler.noteUsed()
                    Diagnostics.shared.finish(pasteOutcome: "command", finalText: cleaned)
                    state.statusMessage = "Handled by the assistant."
                    return
                case .dictation:
                    break
                }
                state.transcript.latestConfirmed = cleaned
                state.transcript.latestPartial = ""
                let entryID = state.appendHistory(text: cleaned, engine: state.selectedEngine)
                // Written *before* the paste, so the polish and the delivery — both of
                // which land later — have a row to attach themselves to. A trace that
                // waited for them would be missing for the whole time the user is most
                // likely to go looking for it.
                let trace = traceBuilder.build(finalText: cleaned)
                state.traces.record(trace)
                reminderScheduler.noteUsed()
                let wordCount = WordCount.count(cleaned)
                Analytics.shared.send(.dictationCompleted(
                    engine: state.selectedEngine.rawValue,
                    duration: sessionDuration,
                    wordCount: wordCount
                ))
                Diagnostics.shared.noteFrontApp(
                    name: front?.localizedName ?? "unknown",
                    bundleID: front?.bundleIdentifier ?? "")
                // Roll the durable totals onto the analytics *person*. Read after
                // `SessionAccounting.account` above has already folded this session
                // in, so the totals include it — this reports the store, it does not
                // record anything itself.
                //
                // This is what makes "which accounts are heavy users" a filter
                // rather than an aggregation across every event that account ever
                // sent: PostHog can cohort on a person property directly. On the
                // `.dictation` path only, so the profile reflects delivered work
                // rather than every session that was opened.
                //
                // Only for a session an account owned. Signed out there is no profile
                // to roll them onto, and the store is empty, so the totals would
                // be zeros written to the install's anonymous person.
                if sessionOwner != nil {
                    Analytics.shared.updatePersonProperties([
                        "lifetimeDictations": String(state.usageStore.totalDictations),
                        "lifetimeWords": String(state.usageStore.totalWords),
                        "engine": state.selectedEngine.rawValue,
                    ])
                }
                // What AX sees at the moment we choose the paste route — the
                // evidence for building the "nowhere to type" classifier.
                Diagnostics.shared.noteFocus(FocusedElementInspector.focusDiagnostic())

                var pasteOutcome = "historyOnly"
                var pastedText = cleaned
                if state.autoPasteEnabled {
                    let result = await pasteFinal(cleaned, entryID: entryID, traceID: trace.id)
                    pasteOutcome = result.outcome
                    pastedText = result.pasted
                    // Confirm the moment the text actually lands at the cursor:
                    // a checkmark beat + chime. Routes that pasted somewhere (a
                    // native field, web, or a terminal) count; the clipboard /
                    // no-Accessibility / secure-blocked routes already surface
                    // their own "press ⌘V" hint, so they don't.
                    let deliveredRoutes: Set<String> = ["native", "web", "terminal"]
                    if deliveredRoutes.contains(pasteOutcome), state.undeliveredTranscriptAt == nil {
                        state.deliveredAt = Date()
                        Feedback.delivered(soundEnabled: state.soundEnabled)
                    }
                } else {
                    scheduleRefinement(pasted: cleaned, entryID: entryID,
                                       traceID: trace.id, target: nil)
                }
                state.traces.attachDelivery(trace.id, DeliveryTrace(
                    route: pasteOutcome, appName: front?.localizedName ?? ""))
                Diagnostics.shared.notePolish(timing: polishTiming(for: pasteOutcome))
                Diagnostics.shared.finish(pasteOutcome: pasteOutcome, finalText: pastedText)
                state.statusMessage = "Finished local transcription."
            } catch {
                await handleFailure(error)
            }
        }
    }

    /// Which exit the finalize takes, and the usage record it owes — one decision,
    /// made in one place.
    ///
    /// The defect this shape exists to prevent was a *missing call*: the assistant
    /// and empty exits of `stopRecording` returned before recording anything, so
    /// chord-armed captures and misses never reached the Insights dashboard at all.
    /// A line per exit is precisely the thing that gets forgotten, so `account`
    /// returns the kind it just recorded and the caller branches on that — an exit
    /// cannot be taken without being accounted for. `stopRecording` needs a
    /// microphone and a loaded engine; this doesn't, so it is what the tests pin.
    @MainActor
    struct SessionAccounting {
        let store: UsageStore
        /// The app the session belongs to, snapshotted once by the caller.
        let appName: String
        let appBundleID: String
        let engineRawValue: String

        /// Classify the finished session and fold it into the durable usage stats.
        /// Returns what it recorded, which is also the exit to take: `.empty` and
        /// `.assistant` finish there, `.dictation` goes on to the paste.
        @discardableResult
        func account(
            transcript: String,
            assistantHandled: Bool,
            duration: TimeInterval,
            fixes: FixCounts,
            owner: String?
        ) -> DictationRecord.SessionKind {
            let kind: DictationRecord.SessionKind =
                transcript.isEmpty ? .empty : (assistantHandled ? .assistant : .dictation)
            store.record(
                DictationViewModel.usageRecord(
                    kind: kind,
                    transcript: transcript,
                    duration: duration,
                    appName: appName,
                    appBundleID: appBundleID,
                    engineRawValue: engineRawValue,
                    fixes: fixes),
                owner: owner)
            return kind
        }
    }

    /// The record for one finished session. Pure, so what each exit of the finalize
    /// contributes to usage is testable without a microphone.
    static func usageRecord(
        kind: DictationRecord.SessionKind,
        transcript: String,
        duration: TimeInterval,
        appName: String,
        appBundleID: String,
        engineRawValue: String,
        fixes: FixCounts,
        now: Date = Date()
    ) -> DictationRecord {
        DictationRecord(
            timestamp: now,
            wordCount: WordCount.count(transcript),
            durationSeconds: duration,
            appName: appName,
            appBundleID: appBundleID,
            engineRawValue: engineRawValue,
            fixes: fixes,
            kind: kind)
    }

    /// Kick the optional on-device qwen polish in the background and, when it
    /// produces a better transcript, rewrite the already-pasted text (and the
    /// saved history entry) in place — never blocking, since the deterministic
    /// text was already pasted. Also arms the correction learner on whatever text
    /// ends up on screen, so it never mistakes our own refine for a user fix-up.
    private func scheduleRefinement(pasted: String,
                                    entryID: UUID?,
                                    traceID: UUID?,
                                    target: AXUIElement?) {
        refinementTask?.cancel()
        refinementTask = Task { [weak self] in
            guard let self else { return }
            var onScreen = pasted
            let attempt = await self.llmRefined(pasted)
            // Recorded whatever happened, including the three ways it can decline —
            // the whole point is that "the model was never asked" and "the model was
            // asked and its answer was thrown away" stop looking the same.
            var record = attempt.trace
            if let refined = attempt.text, !Task.isCancelled {
                if let target {
                    // We pasted into a live field — try to fix it in place. Only
                    // mirror the change into history if the field edit actually
                    // took, so history matches what the user sees.
                    let applied = await InPlaceRefiner.apply(
                        pasted: pasted, refined: refined, element: target, injector: self.textInjector)
                    if applied {
                        onScreen = refined
                        if let entryID { self.state.updateHistoryText(entryID, to: refined) }
                        self.notePolished(refined)
                    } else {
                        record = record.settled(
                            as: .notApplied,
                            reason: "The rewrite was good, but the field wouldn't accept "
                                + "an in-place edit, so the first version is what you have.")
                    }
                } else {
                    // Nothing was pasted (no editable target) — history and the
                    // clipboard are the only artifacts, so the polish belongs
                    // there, and the notch hint should offer the better wording.
                    if let entryID { self.state.updateHistoryText(entryID, to: refined) }
                    self.adoptPolishedUndelivered(was: pasted, now: refined)
                    self.notePolished(refined)
                }
            }
            if let traceID { self.state.traces.attachPolish(traceID, record) }
            guard !Task.isCancelled else { return }
            self.armCorrectionLearner(for: onScreen, hasTarget: target != nil)
        }
    }

    /// Show the polished wording in the notch for a beat. Called only from the
    /// paths where the polish actually reached the user (pasted, edited in place,
    /// or left on the clipboard) — a rewrite the user never received would be a
    /// lie on the band.
    private func notePolished(_ text: String) {
        state.polishedText = text
        state.polishedAt = Date()
    }

    /// A polish landed for a transcript that had nowhere to paste. Point the
    /// notch hint (and its Copy button) at the better wording, and swap the
    /// clipboard over too — but only if our own text is still on it, so a copy
    /// the user made in the meantime is never clobbered.
    private func adoptPolishedUndelivered(was deterministic: String, now refined: String) {
        guard state.undeliveredTranscriptAt != nil || state.undeliveredText == deterministic else { return }
        state.undeliveredText = refined
        if NSPasteboard.general.string(forType: .string) == deterministic {
            copyToClipboard(refined)
        }
    }

    /// Run the optional on-device qwen cleanup and return the polished text only
    /// if the feature is enabled, the model is loaded, and the output survives
    /// `CleanupFaithfulnessGuard`. Returns `nil` (→ keep the deterministic paste)
    /// otherwise. Near-instant when disabled or not-yet-ready.
    ///
    /// Flips `state.isPolishing` for the duration so the notch orb can show the
    /// "thinking" figure while the model works — the text is already delivered,
    /// so this is a progress signal, never a block.
    /// Returns the polished text **and** the record of why, so a rewrite that never
    /// reached the user is still explainable. Every `nil` below used to be
    /// indistinguishable from "Smart cleanup is off" on every surface in the app.
    private func llmRefined(_ input: String) async -> PolishAttempt {
        guard !input.isEmpty else {
            return PolishAttempt(text: nil, trace: PolishTrace(
                outcome: .off, reason: "There were no words to polish."))
        }
        guard state.llmCleanupEnabled else { return PolishAttempt(text: nil, trace: .off) }
        let polish = state.llmGrammarPolishEnabled
        let mode = polish ? "Polish my English" : "Light cleanup"
        guard await MlxCleanupService.shared.isReady else {
            Diagnostics.shared.noteLLM(ready: false, raw: nil, accepted: false, ms: 0)
            return PolishAttempt(text: nil, trace: PolishTrace(
                outcome: .modelNotReady, mode: mode, before: input,
                reason: "Smart cleanup is on, but the on-device model wasn't loaded yet."))
        }
        state.isPolishing = true
        defer { state.isPolishing = false }
        let prompt = CleanupPrompt.resolved(grammarPolish: polish)
        let start = Date()
        let cleaned = await MlxCleanupService.shared.clean(
            input, systemPrompt: prompt, grammarPolish: polish)
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        guard let cleaned else {
            Diagnostics.shared.noteLLM(ready: true, raw: nil, accepted: false, ms: ms)
            return PolishAttempt(text: nil, trace: PolishTrace(
                outcome: .noOutput, mode: mode, before: input,
                reason: "The model was asked and returned nothing.", milliseconds: ms))
        }
        let verdict = CleanupFaithfulnessGuard.verdict(
            original: input, cleaned: cleaned, allowRephrase: polish)
        Diagnostics.shared.noteLLM(ready: true, raw: cleaned, accepted: verdict.isAccepted, ms: ms)
        let record = PolishTrace(
            outcome: .applied, mode: mode, before: input, after: cleaned,
            reason: verdict.reason, milliseconds: ms)
        guard verdict.isAccepted else {
            return PolishAttempt(text: nil, trace: record.settled(
                as: .rejected, reason: verdict.reason))
        }
        // An accepted rewrite identical to the input is not a failure and not a
        // change; it used to be filtered at the call site, where it read as a
        // rejection.
        guard cleaned != input else {
            return PolishAttempt(text: nil, trace: record.settled(
                as: .noChange, reason: "The model had nothing to change."))
        }
        return PolishAttempt(text: cleaned, trace: record)
    }

    // MARK: - Day query (Connectors)

    /// Answer a "what's my day" question from the connector instances and drop the
    /// answer into the notch.
    ///
    /// The question text is passed through so a query that **names** an instance
    /// ("what's on my work calendar") is scoped to it; an unqualified one merges every
    /// enabled calendar instance. Instances that couldn't be read are reported as gaps
    /// rather than silently reducing the answer.
    /// If a calendar connector is on but access was never requested, ask now — the
    /// user has just held the chord, which is as explicit as an ask gets. Runs before
    /// the agent so the tools it's about to reach for aren't refused on a permission
    /// nobody was ever prompted for.
    private func requestCalendarAccessIfNeeded() async {
        guard state.connectorStore.hasReadableCalendar,
              CalendarConnector.shared.isUndetermined else { return }
        let granted = await CalendarConnector.shared.requestAccess()
        state.connectorStore.calendarAccessGranted = granted
        guard granted else { return }
        for kind in ConnectorKind.allCases {
            state.connectorStore.clearErrors(ofKind: kind, matching: .needsCalendarAccess)
        }
    }

    /// Answer a day question straight from `DaySummaryService` — no model, no tool
    /// loop. The rung under the agent, so a cold start (or a machine that has never
    /// downloaded the 1.5 GB model) still answers "what's on my calendar" with
    /// something true instead of filing the question as a note.
    private func presentDaySummary(for question: String) async {
        let summary = await DaySummaryService.buildAsync(
            store: state.connectorStore, spokenQuery: question)
        state.activeDaySummary = summary
        state.daySummaryAt = Date()
        state.appendAnswer(
            question: question,
            answer: [summary.headline, summary.detail].filter { !$0.isEmpty }.joined(separator: ". "))
        Feedback.delivered(soundEnabled: state.soundEnabled)
        // Here the detail *is* the answer's second half (the next thing on the
        // calendar), so unlike the agent path it gets spoken.
        state.daySummaryWasSpoken = speakAnswer(
            headline: summary.headline, detail: summary.detail)
    }

    /// The notch line for a transport command.
    ///
    /// Deliberately **not spoken**, unlike every other assistant answer: the result
    /// is already audible — the room goes quiet, or the music comes back — and a
    /// voice saying "Paused" over the silence it just made is the app talking to
    /// hear itself. The one case worth a second line is the command that changed
    /// nothing, which would otherwise look like it was never heard.
    private func presentMediaConfirmation(_ command: MediaCommand, acted: Bool, question: String) {
        presentQuickConfirmation(command.confirmation, detail: acted ? "" : "It was already.",
                                 question: question)
    }

    /// One line for an instruction carried out with no model ("Paused", "Opened
    /// Figma"). Short and not spoken: the result is already audible or on screen.
    private func presentQuickConfirmation(_ headline: String, detail: String, question: String) {
        state.activeDaySummary = DaySummary(
            headline: headline,
            detail: detail,
            events: [],
            gaps: [],
            scopedTo: nil)
        state.daySummaryAt = Date()
        state.daySummaryWasSpoken = false
        state.appendAnswer(question: question, answer: headline)
        Feedback.delivered(soundEnabled: state.soundEnabled)
    }

    // MARK: - Drafts

    private func presentDraft(_ draft: AgentDraft) {
        state.agentDraft = draft
        state.agentDraftAt = Date()
        Feedback.delivered(soundEnabled: state.soundEnabled)
    }

    private func clearDraft() {
        state.agentDraft = nil
        state.agentDraftAt = nil
    }

    /// The draft band's buttons. Replace (or Insert) types the draft into the app it
    /// was written for, and only once the checks at the tap pass; otherwise the text
    /// is copied and the band says why.
    func handleDraftAction(_ action: NotchDraftBanner.Action) {
        guard let draft = state.agentDraft else { return }
        switch action {
        case .dismiss:
            clearDraft()
        case .copy:
            copyToClipboard(draft.text)
            state.statusMessage = "Draft copied."
        case .apply:
            Task { await applyDraft(draft) }
        }
    }

    private func applyDraft(_ draft: AgentDraft) async {
        if let reason = draftBlocker(draft) { return copyInstead(draft, reason) }
        // The same off-main read the chord makes, so a hung app costs the wait and
        // reads as unknown. None for an Insert in a terminal (`readsSelectionAtTap`).
        var selection: SelectionReader.SelectionState?
        if draft.readsSelectionAtTap { selection = await SelectionCapture.state(in: draft.app) }
        if let selection, let reason = draft.selectionBlocker(current: selection) {
            return copyInstead(draft, reason)
        }
        guard state.agentDraft == draft else { return }
        // Again, with nothing between this and the paste: the selection read above
        // can take half a second, long enough to switch apps.
        if let reason = focusBlocker(draft) { return copyInstead(draft, reason) }
        clearDraft()
        // A real ⌘V with the clipboard put back after, never a Return: the draft is
        // typed, and sending it is still the user's own keystroke.
        await pasteViaClipboard(draft.text)
        state.statusMessage = draft.typedLine(after: selection)
    }

    private func copyInstead(_ draft: AgentDraft, _ reason: String) {
        copyToClipboard(draft.text)
        // Only this draft: a newer one may have landed while the check ran.
        if state.agentDraft == draft { state.agentDraft = draft.copyOnly(reason) }
        state.statusMessage = "\(reason) It is on the clipboard."
    }

    /// The two checks that can change in a moment, so they run at the tap and again
    /// right before the paste.
    private func focusBlocker(_ draft: AgentDraft) -> String? {
        // The WindowServer drops a synthesized ⌘V then, and the paste would restore
        // the old clipboard over the draft.
        guard !TerminalApps.secureKeyboardEntryEnabled() else {
            return "Secure Keyboard Entry is on, so this is copy only."
        }
        guard SelectionReader.FrontApp.current()?.pid == draft.app.pid else {
            return AgentDraft.focusMoved
        }
        return nil
    }

    /// Why a tap must copy rather than type. Checked at the tap, not trusted from
    /// when the draft was staged: the user may have moved since. The selection is
    /// checked after this, in `applyDraft`.
    private func draftBlocker(_ draft: AgentDraft) -> String? {
        if let reason = draft.copyOnlyReason { return reason }
        guard permissionsManager.accessibilityGranted() else {
            return "Typing needs Accessibility, so this is copy only."
        }
        return focusBlocker(draft)
    }

    // MARK: - Reading answers aloud

    /// Read an answer out loud, if the user wants that for this kind of answer.
    ///
    /// Returns whether it will speak, which the caller records as
    /// `state.daySummaryWasSpoken` — that's what tells the notch to hold the band for
    /// the voice instead of running its silent-reading clock down behind it.
    ///
    /// - Parameter detail: the banner's second line. `nil` where it's provenance chrome
    ///   worth seeing and not worth hearing; passed through where it carries the answer.
    @discardableResult
    private func speakAnswer(headline: String, detail: String?) -> Bool {
        guard state.speakAnswersEnabled else { return false }
        // Every answer now comes from a question the user just asked out loud, so
        // there is no second, unprompted-speech consent to check — scheduled
        // automations, the only thing that could talk without being asked, are gone.
        // The mic guard stays: an answer can still land while a new dictation has
        // already started, and talking into a live microphone puts the app's own
        // voice in the transcript.
        guard state.phase == .idle else { return false }

        let speaker = answerSpeaker ?? makeAnswerSpeaker()
        return speaker.speak(headline: headline, detail: detail)
    }

    private func makeAnswerSpeaker() -> AnswerSpeaker {
        let speaker = AnswerSpeaker(preferences: { [state] in
            AnswerSpeaker.Preferences(
                engine: state.answerVoiceEngine,
                systemVoiceIdentifier: state.systemVoiceIdentifier,
                naturalVoiceID: state.naturalVoiceID)
        })
        // The speaker never writes `AppState` itself — it reports, and the view model
        // (the only permitted writer) records.
        speaker.onStateChange = { [weak self] speaking in
            self?.state.isSpeakingAnswer = speaking
        }
        speaker.onNaturalReady = { [weak self] in
            self?.state.naturalVoiceReady = true
            self?.state.naturalVoiceFailed = false
        }
        speaker.onNaturalFailure = { [weak self] _ in
            self?.state.naturalVoiceReady = false
            self?.state.naturalVoiceFailed = true
        }
        answerSpeaker = speaker
        return speaker
    }

    /// Stop talking. Barge-in from a new recording, and the app quitting.
    func stopSpeaking() {
        answerSpeaker?.stop()
    }

    /// Speak a sample line so the user can hear a voice before choosing it.
    func previewVoice() {
        (answerSpeaker ?? makeAnswerSpeaker()).preview()
    }

    /// Replay a logged answer from the Today card.
    ///
    /// Deliberately **not** routed through `speakAnswer`: this is a direct tap on a
    /// speaker button, so it ignores the "read answers aloud" preference — the user
    /// just asked for this one. It still declines while the mic is live.
    func speakLoggedAnswer(_ entry: AnsweredQuestion) {
        guard state.phase == .idle else { return }
        (answerSpeaker ?? makeAnswerSpeaker()).speak(headline: entry.answer, detail: nil)
    }

    /// Set once the default natural voice has started its own download this launch.
    private var naturalVoiceAutoInstallTried = false
    /// The voice engine `reconcileSpeech` saw last, so it warms the natural voice on a
    /// switch to it rather than on every tick.
    private var reconciledVoiceEngine: AnswerVoiceEngine?

    /// Kick off (or retry) the natural voice's download, then warm it. Asked for
    /// (Settings, or the default voice's one fetch), so it warms even inside the
    /// backoff after a failed load.
    func downloadNaturalVoice() {
        guard state.naturalVoiceDownload == nil else { return }
        state.naturalVoiceFailed = false
        Task { [weak self] in
            guard let self else { return }
            do {
                try await NaturalVoiceInstaller.install { progress in
                    Task { @MainActor [weak self] in self?.state.naturalVoiceDownload = progress }
                }
                self.state.naturalVoiceDownload = nil
                (self.answerSpeaker ?? self.makeAnswerSpeaker()).prewarmNaturalVoiceIfNeeded(force: true)
            } catch {
                Log.modelPrep.error(
                    "Natural voice install failed: \(error.localizedDescription, privacy: .public)")
                self.state.naturalVoiceDownload = nil
                self.state.naturalVoiceFailed = true
            }
        }
    }

    /// Called from the AppDelegate's 0.5 s tick. Three cheap jobs, all no-ops most of
    /// the time, and the first one is not optional:
    ///
    /// 1. **Un-stick the banner.** While `isSpeakingAnswer` is true the refresh loop
    ///    pins `daySummaryAt` to now, so a speaking flag that never cleared — a backend
    ///    that died, a callback that never arrived — would hold the notch open forever.
    ///    Reconciling against the speaker's own view of whether it's running is the
    ///    backstop for that.
    /// 2. **Enforce a ceiling.** `SpokenAnswer` caps the text, so anything still going
    ///    after `maxHoldSeconds` is wedged rather than long.
    /// 3. **Honour the switches** — turning speech off, or switching away from the
    ///    natural voice, should take effect now rather than after the current answer.
    func reconcileSpeech() {
        // Deliberately does not create the speaker: most users never speak an answer.
        guard let speaker = answerSpeaker else {
            if state.isSpeakingAnswer { state.isSpeakingAnswer = false }
            return
        }
        if state.isSpeakingAnswer, !speaker.isRunning {
            state.isSpeakingAnswer = false
        }
        if let startedAt = speaker.startedAt,
           Date().timeIntervalSince(startedAt) > AnswerSpeaker.maxHoldSeconds {
            speaker.stop()
        }
        if !state.speakAnswersEnabled, state.isSpeakingAnswer {
            speaker.stop()
        }
        if state.naturalVoiceRetryRequested {
            state.naturalVoiceRetryRequested = false
            downloadNaturalVoice()
        }
        let previousEngine = reconciledVoiceEngine
        reconciledVoiceEngine = state.answerVoiceEngine
        if state.answerVoiceEngine == .natural {
            // The natural voice is the default, so it has to fetch itself: once per
            // launch, from the first answer that wanted speaking (the speaker only
            // exists from then), never at launch. That answer is read by the system
            // voice; a failure is retried only from Settings.
            if NaturalVoicePolicy.shouldAutoInstall(
                alreadyTried: naturalVoiceAutoInstallTried,
                installed: NaturalVoiceInstaller.isInstalled,
                downloading: state.naturalVoiceDownload != nil) {
                naturalVoiceAutoInstallTried = true
                downloadNaturalVoice()
            }
            // Only on a switch to it. Warming on every tick reloaded the models within
            // half a second of their idle unload, so they were never unloaded at all,
            // and retried a failed load twice a second. A cold answer warms it anyway
            // (`NaturalSpeechSynthesizer.speak`).
            if NaturalVoicePolicy.shouldWarmOnTick(previous: previousEngine,
                                                   current: state.answerVoiceEngine) {
                speaker.prewarmNaturalVoiceIfNeeded()
            }
            // Guarded: an unguarded write would push an @Observable change through
            // every observer twice a second for the life of the process, which is the
            // same per-tick cost the tray refresher is careful to avoid.
            if state.naturalVoiceReady != speaker.naturalVoiceIsReady {
                state.naturalVoiceReady = speaker.naturalVoiceIsReady
            }
        } else if state.naturalVoiceReady {
            // Switched away — hand the models back now rather than waiting out the idle
            // timer. Releasing promptly is the whole memory argument for this backend.
            speaker.releaseNaturalVoice()
            state.naturalVoiceReady = false
        }
    }

    // MARK: - The assistant (fn + control)

    /// The command chord (fn + control) became complete.
    ///
    /// Two cases, and the difference is whether anything is already recording:
    /// - **nothing running** → start a session armed as a command, owned by the
    ///   chord, so breaking the chord ends it (plain push-to-talk).
    /// - **a session already running** → just re-label it. The chord shares the fn
    ///   key with the default push-to-talk, so pressing fn a hair before control
    ///   has already started an ordinary dictation; re-labelling keeps every frame
    ///   of audio the user has spoken, where a restart would drop the first word.
    ///   That session stays owned by the key that started it.
    func handleCommandChordEngaged() {
        // Where Notes & Reminders is closed the chord means nothing: arming a
        // session we'd have to un-arm at the end would put "Note or reminder" in
        // the notch and then paste the words anyway.
        guard FeatureFlags.connectorsAndNotesAvailable else { return }
        // Only the two accepted paths below call `selectionCapture.begin`, which also
        // records whether this press keeps the capture local. A refused press records
        // nothing, so it cannot change a capture that is still finishing.
        if state.canStop || state.phase == .preparingModels {
            setCommandArmed(true)
            state.statusMessage = "Listening for the assistant..."
            selectionCapture.begin(frontAppAtPress())
            return
        }
        if state.preparingEngine != nil {
            state.statusMessage = "Voice engine is still getting ready."
            return
        }
        guard state.canStart else { return }
        commandChordOwnsSession = true
        selectionCapture.begin(after: { startRecording(command: true) }, app: frontAppAtPress)
    }

    /// The chord broke (either key came up). Only stops the session when the chord
    /// is what opened it — otherwise the push-to-talk key is still holding it, and
    /// letting go of control must not cut the recording short.
    func handleCommandChordReleased() {
        guard commandChordOwnsSession else { return }
        commandChordOwnsSession = false
        requestEnd()
    }

    /// A press of the chord or the agent key with no account.
    ///
    /// The assistant is behind sign-in (owner decision D2, 2026-11-27), so nothing
    /// runs and nothing is armed. Two cases, and the difference is whether the
    /// push-to-talk key already opened a session (fn is pressed a hair before
    /// control, so it usually has):
    /// - **nothing running** → there are no words. Say so on the notch.
    /// - **a session running** → its words were meant for the assistant, so they
    ///   are not typed, and not dropped either: `holdWordsUntilSignedIn` keeps them
    ///   at the stop.
    func refuseForSignIn(_ message: String) {
        // Where Notes & Reminders is closed the chord means nothing at all: the
        // words are plain dictation, as `handleCommandChordEngaged` has it.
        guard FeatureFlags.connectorsAndNotesAvailable else { return }
        showSignInPrompt(message)
        if state.canStop || state.phase == .preparingModels {
            holdWordsForSignIn = true
        }
    }

    /// The notch's short sign-in prompt: the confirmation band, with a tap that
    /// opens sign-in (`AppDelegate`'s `onOpenNotes` sends a signed-out tap there).
    /// No chime: nothing succeeded.
    func showSignInPrompt(
        _ message: String,
        detail: String = "Tap to sign in. Dictation works without an account."
    ) {
        showCommandConfirmation(
            message, icon: "person.crop.circle.badge.exclamationmark", detail: detail,
            window: AppState.commandConfirmationDuration, chime: false)
    }

    /// Keep the words of a capture the assistant would have taken, when there is no
    /// account for it. They are **never typed** (the press meant "assistant", so
    /// typing them into the user's editor is the one outcome it rules out) and
    /// **never dropped**: they go on the clipboard and into the history, where
    /// "Paste Last Transcript" in the tray finds them, and the band says so. Returns
    /// `true`, so the caller suppresses the paste.
    @discardableResult
    func holdWordsUntilSignedIn(_ text: String, spoken: SpokenCapture) -> Bool {
        let startedAt = Date()
        var trace = spoken.trace(at: startedAt)
        copyToClipboard(text)
        _ = state.appendHistory(text: text, engine: state.selectedEngine)
        showSignInPrompt(
            "Sign in to use the assistant",
            detail: "Your words are copied. Tap to sign in.")
        state.statusMessage = "Sign in to use the assistant."
        trace.decisions.append(TraceDecision(
            title: "Sign-in needed",
            detail: "You held the assistant chord, but the assistant needs an account. "
                + "The words were copied and kept in history instead of being typed.",
            taken: true))
        trace.answer = "Sign in to use the assistant."
        finish(trace, since: startedAt)
        return true
    }

    /// Mirror of the Clerk session for the views (`AppState.accountSignedIn`).
    /// Guarded: the 0.5 s reconcile calls it on every tick, and an unguarded write
    /// would push an @Observable change through every observer twice a second.
    func setAccountSignedIn(_ signedIn: Bool) {
        if state.accountSignedIn != signedIn { state.accountSignedIn = signedIn }
    }

    /// The tray's pause item for the user's endpoint. Paused, every capture stays on
    /// this Mac; the address, the consent and the key are kept.
    func setAgentEndpointPaused(_ paused: Bool) {
        state.agentEndpoint.paused = paused
    }

    /// The tray's pause item for the connected tool. Paused, the tool is skipped and the
    /// endpoint runs if it is on; the choice, the consent and the Test are kept.
    func setConnectedToolPaused(_ paused: Bool) {
        state.connectedTool.paused = paused
    }

    /// Mirror the private arm into `AppState` so the notch can say which of the two
    /// things the band is doing. One writer, so the two can't drift.
    private func setCommandArmed(_ armed: Bool) {
        commandArmed = armed
        state.commandCaptureArmed = armed
    }

    // MARK: - The agent key

    /// The agent key went down: start (or re-label) a capture whose words go to a
    /// coding agent.
    ///
    /// Mirrors the assistant chord exactly, and for the same reason: this key can be
    /// pressed a moment after the push-to-talk key, so a session may already be in
    /// flight. Re-labelling keeps every frame of audio where a restart would drop the
    /// opening word.
    func handleAgentKeyStart() {
        agentKeyDownAt = Date()
        // Remember what was on screen at the press: a tap dismisses it, while a
        // hold talks — and the hold must start recording *now*, band open or not,
        // or the first word is lost.
        agentGlanceWasOpenAtKeyDown = state.agents.isGlanceOpen
        guard state.agents.isAvailable else {
            state.statusMessage = "No coding agent is running on this Mac."
            return
        }
        if state.canStop || state.phase == .preparingModels {
            setAgentArmed(true)
            state.statusMessage = "Listening for the agent..."
            return
        }
        if state.preparingEngine != nil {
            state.statusMessage = "Voice engine is still getting ready."
            return
        }
        guard state.canStart else { return }
        agentKeyOwnsSession = true
        setAgentArmed(true)
        startRecording()
    }

    /// The agent key came up.
    ///
    /// **Hold means talk; a quick tap means look.** One key, two gestures, in the
    /// spirit of the push-to-talk key's own hold / double-tap / toggle set — because
    /// the alternative was a second binding for "show me the sessions", and a
    /// shortcut per surface is exactly what makes a keyboard unlearnable.
    ///
    /// A tap is resolved *here*, on the release, rather than by delaying the start:
    /// starting on the press is what keeps the first word of a real dictation, and
    /// nothing about a sub-`tapMaxHold` press is worth transcribing anyway.
    func handleAgentKeyStop() {
        let heldFor = agentKeyDownAt.map { Date().timeIntervalSince($0) } ?? .infinity
        agentKeyDownAt = nil

        if heldFor < Self.agentTapMaxHold {
            if agentKeyOwnsSession { cancelSession() }
            agentKeyOwnsSession = false
            setAgentArmed(false)
            // A tap on an open band dismisses it and stops there; a tap on a bare
            // notch opens the glance. Without the distinction, tapping to dismiss
            // a reply immediately replaced it with the session list.
            if agentGlanceWasOpenAtKeyDown {
                state.agents.closeGlance()
            } else {
                state.agents.toggleGlance()
            }
            return
        }

        guard agentKeyOwnsSession else { return }
        agentKeyOwnsSession = false
        requestEnd()
    }

    /// Longest press still read as a tap. Matches `HotkeyGesture.tapMaxHold`, which
    /// is the same judgement about the same physical gesture.
    private static let agentTapMaxHold: TimeInterval = 0.35

    private func setAgentArmed(_ armed: Bool) {
        agentArmed = armed
        state.agentCaptureArmed = armed
    }

    /// Send an armed capture to a coding agent. Returns `true` when the words were
    /// delivered, so the caller suppresses the paste.
    ///
    /// When delivery fails — no server, no session and nowhere to start one — the
    /// words are **not** silently dropped and **not** pasted into whatever app
    /// happens to be in front. They go to the undelivered banner with its Copy
    /// button, because the user held a key that means "send this to the agent", and
    /// typing it into their editor is the one outcome that key press ruled out.
    private func routeAgentCapture(_ text: String, spoken: SpokenCapture) async -> Bool {
        let startedAt = Date()
        var trace = spoken.trace(at: startedAt)
        let delivered = await state.agents.deliver(
            prompt: text, startingIn: state.resolvedAgentDirectory)
        guard !delivered else {
            let target = state.agents.promptTarget?.repo ?? "the agent"
            state.statusMessage = "Sent to \(target)."
            trace.decisions.append(TraceDecision(
                title: "Coding agent",
                detail: "You held the agent key, so the words went to \(target) instead of "
                    + "being typed.",
                taken: true))
            trace.answer = "Sent to \(target)."
            trace.provenance = target
            trace.createdSomething = true
            finish(trace, since: startedAt)
            return true
        }
        copyToClipboard(text)
        state.undeliveredText = text
        state.undeliveredTranscriptAt = Date()
        state.statusMessage = state.agents.isAvailable
            ? "No session to send to. Set a project folder in Settings."
            : "No coding agent is running on this Mac."
        trace.decisions.append(TraceDecision(
            title: "Coding agent",
            detail: state.agents.isAvailable
                ? "No session to send to, and no project folder is set, so the words were "
                    + "copied instead of typed."
                : "No coding agent is running on this Mac, so the words were copied "
                    + "instead of typed.",
            taken: true))
        trace.answer = state.statusMessage
        finish(trace, since: startedAt)
        return true
    }

    /// What the finalize hands the assistant tiers: the words, and the record of how
    /// they got that way.
    ///
    /// Passed down rather than re-derived, because by the time a tier runs the raw
    /// transcript and the stage chain exist only as locals inside the finalize — and
    /// "the assistant answered the wrong question" is very often "the assistant was
    /// handed the wrong words", which is unanswerable without both.
    struct SpokenCapture {
        let heard: String
        let asked: String
        let stages: [TraceStage]

        func trace(at askedAt: Date) -> AssistantTrace {
            AssistantTrace(askedAt: askedAt,
                           heard: TraceText.clamp(heard),
                           asked: TraceText.clamp(asked),
                           stages: stages)
        }
    }

    /// Stamp the elapsed time and file it. One exit for every assistant tier, so a
    /// route can't be added that quietly records nothing — the same discipline
    /// `SessionAccounting` enforces for the usage record.
    private func finish(_ trace: AssistantTrace, since startedAt: Date) {
        var sealed = trace
        sealed.milliseconds = Int(Date().timeIntervalSince(startedAt) * 1000)
        state.traces.record(sealed)
    }

    /// Carry out an armed capture. Returns `true` when it handled the text (the
    /// caller then suppresses the paste).
    ///
    /// Three tiers, in order:
    ///
    /// 1. **The agent** (`CommandAgentService`) — the reasoning model with tools, and
    ///    the whole of the assistant. It can file a reminder with a time buried
    ///    mid-sentence, read the calendar, run a connector write (which raises the
    ///    usual approval card), or simply answer. Tried first whenever the on-device
    ///    model is loaded.
    /// 2. **The deterministic day summary** — for a capture that reads as a question
    ///    about the day when the agent couldn't take it. This is the one place
    ///    `DayQueryDetector` is still allowed to run, and it's safe here precisely
    ///    because it is *not* deciding whether to suppress the paste: the chord
    ///    already did that. It only picks which of two handlings an armed capture
    ///    gets, so a false positive costs a wrong-shaped answer, not a lost
    ///    transcript. It answers from `DaySummaryService` with no model at all, so
    ///    "what's on my calendar" still works on a cold start.
    /// 3. **The deterministic gate** — the original keyword path: no model loaded, an
    ///    exhausted loop, or a model that talked when the words said to file.
    ///
    /// Because the user held a key that *means* "talk to the assistant", no tier
    /// declines on content: a capture with no trigger at all is still filed — as a
    /// note, the kind that needs nothing but words. Pasting "take a note buy milk"
    /// into the user's editor is the one outcome the key press rules out, so the last
    /// tier is what guarantees the words land somewhere even when the model is no
    /// help. The last tier does not file the words after the user refused that save
    /// on its card (`refusedSave`).
    private func routeCommandCapture(_ text: String, spoken: SpokenCapture,
                                     selectionRead: Task<SelectionContext?, Never>?,
                                     keyDownApp: SelectionReader.FrontApp?,
                                     pressStaysLocal: Bool) async -> Bool {
        // Where Notes & Reminders is closed this whole path stays off. Routing
        // would swallow the transcript — suppressing the paste and filing it into
        // a store with no openable surface — so "remind me to call mom" would
        // silently vanish. Better to just paste the words.
        guard FeatureFlags.connectorsAndNotesAvailable else { return false }
        // The denominator for every assistant number below: how often the chord
        // was actually used, before any tier has had a chance to take it.
        Analytics.shared.send(.assistantInvoked)
        // Taken here, before any tier, so whatever this capture becomes replaces it.
        let followUp = followUps.take()
        // Using the chord is what asks for the assistant's model — nothing fetches
        // it at launch. This capture is **not** made to wait on it: the fetch runs
        // in the background and the tiers below take the deterministic path exactly
        // as they do today, so the words still land. It is the *next* command that
        // gets a model.
        assistantModelManager.prepareForFirstUse()
        let startedAt = Date()
        var trace = spoken.trace(at: startedAt)
        // A new command replaces a draft still waiting on the band.
        clearDraft()

        // Transport commands come first, ahead of the calendar prompt and the model.
        // "Pause the music" is an instruction about the machine the user is holding,
        // it is exact, and making it wait on a 1.5 GB model to load — or answering it
        // by filing a note called "pause" — is the kind of miss that makes people stop
        // using the chord.
        if let command = MediaCommandDetector.detect(text) {
            let sent = await MediaController.perform(command)
            // A spoken "pause" almost always arrives at music this app already
            // silenced when the chord went down, so `sent` is false and the honest
            // answer is still "Paused" rather than "it was already".
            let wasHoldingPause = mediaPauser.yieldToUser()
            let acted = sent || (command == .pause && wasHoldingPause)
            presentMediaConfirmation(command, acted: acted, question: text)
            trace.decisions.append(TraceDecision(
                title: command.confirmation,
                detail: acted
                    ? "It reads as a transport command, so it went straight to whatever "
                        + "is playing — no model, no connector."
                    : "It reads as a transport command, and playback was already in "
                        + "that state, so nothing was sent.",
                taken: true))
            trace.answer = command.confirmation
            trace.provenance = "Media controls"
            finish(trace, since: startedAt)
            return true
        }

        // "Volume up", "mute", "set the volume to 30": the same shape, one more whole-capture
        // match (`VolumeCommandDetector`), and no model.
        if let command = VolumeCommandDetector.detect(text) {
            perform(command, question: text, trace: &trace)
            finish(trace, since: startedAt)
            return true
        }

        // "Open Figma" and "go to github.com", ahead of the model for the same reason:
        // exact, about this Mac, and not worth a model load. Only a whole capture in a
        // closed form matches (`AgentIntentMatcher`); anything else goes on below.
        if let intent = AgentIntentMatcher.match(text) {
            await perform(intent, question: text, trace: &trace)
            finish(trace, since: startedAt)
            return true
        }

        await requestCalendarAccessIfNeeded()

        var attempt = await runCommandAgent(text, selectionRead: selectionRead, followUp: followUp,
                                            keyDownApp: keyDownApp, pressStaysLocal: pressStaysLocal)
        // A save the user refused on its card stays refused. The service's own
        // decision says the words go on to be filed, which is no longer true.
        let refused = Self.refusedSave(handled: attempt.handled, calls: attempt.calls)
        if let refused {
            attempt.decision = TraceDecision(
                title: attempt.decision.title,
                detail: refused.authorization == .timedOut
                    ? "Nobody answered the card for this save, so nothing was saved and the words "
                        + "were not filed another way."
                    : "The card for this save was declined, so nothing was saved and the words "
                        + "were not filed another way.",
                taken: true)
        }
        trace.decisions += attempt.priorDecisions + [attempt.decision]
        trace.connectorsAllowed = attempt.connectorsAllowed
        trace.toolsOffered = attempt.toolsOffered
        trace.calls = attempt.calls
        trace.turns = attempt.turns
        trace.endpoint = attempt.endpoint
        trace.handOff = attempt.handOff
        if attempt.handled {
            trace.answer = attempt.answer
            trace.provenance = attempt.provenance
            trace.createdSomething = attempt.createdSomething
            Analytics.shared.send(.assistantRouted(route: .agent))
            finish(trace, since: startedAt)
            return true
        }
        // No chime: nothing was delivered.
        if let refused {
            showCommandConfirmation(
                "Nothing saved", icon: "xmark.circle",
                detail: refused.authorization == .timedOut ? "Nobody answered the card" : "The card was declined",
                window: AppState.commandConfirmationDuration, chime: false)
            trace.answer = "Nothing saved."
            trace.provenance = ""
            Analytics.shared.send(.assistantRouted(route: .agent))
            finish(trace, since: startedAt)
            return true
        }

        let hasCalendar = state.connectorStore.hasReadableCalendar
        let readsAsDayQuery = DayQueryDetector.matches(text)
        if hasCalendar, readsAsDayQuery {
            trace.decisions.append(TraceDecision(
                title: "Day summary",
                detail: "It reads as a question about your day and a calendar is "
                    + "connected, so it was answered straight from the calendar with no "
                    + "model involved.",
                taken: true))
            await presentDaySummary(for: text)
            trace.answer = state.activeDaySummary?.headline ?? ""
            trace.provenance = state.activeDaySummary?.detail ?? ""
            Analytics.shared.send(.assistantRouted(route: .daySummary))
            finish(trace, since: startedAt)
            return true
        }
        trace.decisions.append(TraceDecision(
            title: "Day summary",
            detail: hasCalendar
                ? "Skipped — this doesn't read as a question about your day."
                : "Skipped — no calendar is connected.",
            taken: false))

        let fallback = ClassifiedIntent.armedCapture(of: text)
        // After a loop that spent its whole budget (90 s on the reasoning model) the
        // band has said "Working on it" all that time, and the model may still be busy
        // with the turn the loop walked away from; the deterministic reading files the
        // words now rather than queueing another generation behind that one.
        let refined = attempt.budgetSpent
            ? fallback
            : await classifyIntent(text, fallback: fallback)
        let intent = refined.kind == .dictation ? fallback : refined
        // The trigger-stripped words, used wherever the model left a piece empty.
        let payload = CommandDetector.detect(text)?.payload ?? text
        Analytics.shared.send(.assistantRouted(route: .deterministic))
        if intent.kind == .reminder {
            createReminder(from: intent, fallbackTitle: payload)
            trace.answer = "Reminder saved."
        } else {
            createNote(from: intent, fallbackBody: payload, transcript: text)
            trace.answer = "Note saved."
        }
        // The last rung exists so the words always land somewhere, and that is worth
        // saying plainly: filing a question as a note is what the surface is being
        // asked to explain most of the time.
        trace.decisions.append(TraceDecision(
            title: intent.kind == .reminder ? "Filed as a reminder" : "Filed as a note",
            detail: "Nothing above could act on this, and a capture made with the chord "
                + "is never pasted — so the words were kept in Notes & Reminders rather "
                + "than lost.",
            taken: true))
        trace.provenance = "Saved to Notes & Reminders"
        trace.createdSomething = true
        finish(trace, since: startedAt)
        return true
    }

    /// Run the spoken command through the agent. Returns `true` when it acted, in
    /// which case the notch is already carrying its answer.
    ///
    /// Gated on the model being **already loaded** for the same reason the classifier
    /// is: a command must never block on a cold 1.5 GB download. Connector tools join
    /// the tool set only when the user has opted the assistant into their connectors
    /// (`connectorAgentEnabled`); the notes and reminders tools are always there,
    /// because filing what you just said is what the chord means.
    /// What the agent tier did, and everything the trace needs to explain it.
    ///
    /// A bare `Bool` is what the routing needs; it is also what made "the agent was
    /// never even started" and "the agent ran, called three tools and gave up"
    /// indistinguishable to the user.
    private struct AgentAttempt {
        let handled: Bool
        var decision: TraceDecision
        var toolsOffered: [String] = []
        var connectorsAllowed = false
        var calls: [ToolCallTrace] = []
        var turns: [TraceTurn] = []
        var answer = ""
        var provenance = ""
        var createdSomething = false
        /// The loop ran out of time or steps (`CommandAgentService.Run.budgetSpent`).
        var budgetSpent = false
        /// Escape stopped the run. No other tier may take the words after that.
        var cancelled = false
        /// Rungs decided before this one, such as the endpoint tier that declined.
        var priorDecisions: [TraceDecision] = []
        /// What went to the user's endpoint, or nil when nothing left the Mac.
        var endpoint: EndpointSendTrace?
        /// The task handed to the Desk, or nil.
        var handOff: HandOffTrace?
    }

    /// A spoken volume command, carried out with no model and no card. The words are the
    /// consent, as they are for "pause the music".
    private func perform(_ command: VolumeCommand, question: String, trace: inout AssistantTrace) {
        let sent = VolumeController.perform(command)
        let line = sent ? command.confirmation : "Couldn't change the volume"
        presentQuickConfirmation(line, detail: "", question: question)
        trace.decisions.append(TraceDecision(
            title: line,
            detail: "The words are a volume command, so it went straight to the system "
                + "volume — no model, no card.",
            taken: true))
        trace.answer = line
        trace.provenance = "Volume"
        trace.createdSomething = sent
    }

    /// Carry out a fast-path intent. An app opens at once: the user's own words name
    /// an app this Mac has, the same consent "pause the music" carries. A link goes
    /// through the device route, so it raises the card like every link.
    private func perform(_ intent: AgentIntent, question: String,
                         trace: inout AssistantTrace) async {
        switch intent {
        case .openApp(let app):
            let opened = DeviceToolRunner.Environment.live.openApp(app.url)
            let line = opened ? "Opened \(app.name)" : "Couldn't open \(app.name)"
            presentQuickConfirmation(line, detail: DeviceToolCatalog.thisMacLabel, question: question)
            trace.decisions.append(TraceDecision(
                title: line,
                detail: "The words name an app on this Mac, so it was opened straight away "
                    + "— no model, no card.",
                taken: true))
            trace.answer = line
            trace.provenance = DeviceToolCatalog.thisMacLabel
            trace.createdSomething = opened

        case .openURL(let url):
            // Through the router, so the call is journalled like one the model made.
            let router = CommandToolRouter(
                local: LocalToolRunner(notes: state.notesStore),
                connectors: nil,
                device: DeviceToolRunner(
                    store: state.connectorStore,
                    requestApproval: { [approvals = state.approvals] in await approvals.request($0) }))
            let result = await router.run(ToolCall(tool: DeviceToolCatalog.openURL.name,
                                                   arguments: ["url": url.absoluteString]))
            let host = url.host() ?? url.absoluteString
            let line = result.ok ? "Opened \(host)" : "Didn't open \(host)"
            presentQuickConfirmation(line, detail: result.ok ? "In your browser" : "", question: question)
            trace.calls = router.journal
            trace.decisions.append(TraceDecision(
                title: line,
                detail: "The words name a site, so it went to the approval card with no model, "
                    + "the way every link does.",
                taken: true))
            trace.answer = line
            trace.provenance = result.ok ? "In your browser" : ""
            trace.createdSomething = result.ok
        }
    }

    /// One remote tier first when the user set one (`remotePlan`), then the on-device tier.
    ///
    /// **Text only leaves the Mac, never audio**, and only after the consent sheet for
    /// that tool or endpoint. A password manager in front or secure input on keeps the
    /// capture on this Mac. A remote tier that fails (an error, a timeout, a reply it
    /// cannot read, a tool that is no longer what its Test passed on) or acts on nothing
    /// hands the words to the on-device tier, unless it already created something (filing
    /// them again would be a second copy) or Escape stopped it.
    /// - Parameter pressStaysLocal: a chord press of this capture's own session saw a
    ///   password manager or secure input (`SelectionCapture.Session.staysLocal`), taken
    ///   at stop.
    private func runCommandAgent(_ text: String,
                                 selectionRead: Task<SelectionContext?, Never>?,
                                 followUp: FollowUpWindow.Digest?,
                                 keyDownApp: SelectionReader.FrontApp?,
                                 pressStaysLocal: Bool) async -> AgentAttempt {
        let endpoint = state.agentEndpoint
        let tool = state.connectedTool
        // Decided whether or not a remote tier is on, so a capture that stayed local
        // marks its follow-up even while the tier is paused.
        let keptLocal = AgentEndpoint.staysLocal(
            frontBundleID: SelectionReader.FrontApp.current()?.bundleID,
            secureInput: TerminalApps.secureKeyboardEntryEnabled(),
            atPress: pressStaysLocal,
            followUpKeptLocal: followUp?.keptLocal ?? false)
        // File checks only: a tool that changed since its Test leaves the choice to the
        // endpoint, before anything is started.
        let installed = ConnectedTool.installed(tool)
        let plan = Self.remotePlan(tool: tool, installed: installed?.binary, endpoint: endpoint,
                                   available: FeatureFlags.agentEndpointAvailable, keptLocal: keptLocal)
        guard let tier = plan.tier, let name = tier.remoteName else {
            var local = await runOnDeviceAgent(text, selectionRead: selectionRead,
                                               followUp: followUp, keptLocal: keptLocal,
                                               keyDownApp: keyDownApp)
            local.priorDecisions.insert(contentsOf: plan.skipped, at: 0)
            return local
        }
        /// The on-device tier, with the remote rungs that were skipped and why.
        func skipped(_ detail: String) async -> AgentAttempt {
            var local = await runOnDeviceAgent(text, selectionRead: selectionRead, followUp: followUp,
                                               keptLocal: false, keyDownApp: keyDownApp)
            local.priorDecisions.insert(contentsOf: plan.skipped
                + [TraceDecision(title: name, detail: detail, taken: false)], at: 0)
            return local
        }
        // Again after that wait (up to half a second): a sign-out, a revoke or a pause
        // in it keeps the words on this Mac. No await between here and the run's task,
        // which `handleSignOut` cancels from then on.
        let (selection, stillOn) = await Self.settleThenCheck(selectionRead) {
            tier == .endpoint
                ? Self.endpointMayStillSend(copied: endpoint, current: state.agentEndpoint)
                : Self.connectedToolMayStillSend(copied: tool, current: state.connectedTool)
        }
        guard stillOn else {
            return await skipped("Skipped — it was turned off, or you signed out, while the selection "
                + "was read, so nothing left this Mac.")
        }
        let sent: EndpointSendLog
        let generate: AgentLoop.GenerateNative
        if tier == .endpoint {
            sent = EndpointSendLog(host: endpoint.host)
            guard var generator = CloudToolGenerator(endpoint: endpoint, apiKey: AgentEndpoint.apiKey(),
                                                     sent: sent) else {
                return await runOnDeviceAgent(text, selectionRead: selectionRead, followUp: followUp,
                                              keptLocal: false, keyDownApp: keyDownApp)
            }
            generator.mayContinue = { [weak self] in await self?.endpointStillOn(endpoint) ?? false }
            generate = generator.generate
        } else {
            // `remotePlan` chose the tool only with these in hand.
            guard let kind = tool.kind, let tested = tool.tested, let installed else {
                return await skipped("Skipped — it could not be found, so nothing left this Mac.")
            }
            sent = EndpointSendLog(host: name, tool: name)
            var generator = ConnectedToolGenerator(kind: kind, executable: installed.path, tested: tested, sent: sent)
            generator.mayContinue = { [weak self] in await self?.toolStillOn(tool) ?? false }
            generator.onUntrusted = { [weak self] in await self?.forgetTest(tested) }
            generate = generator.generate
        }
        var remote = await runAgent(text, selection: selection, followUp: followUp,
                                    tier: tier, generateNative: generate, keyDownApp: keyDownApp)
        (remote.decision, remote.endpoint) = Self.remoteOutcome(remote.decision, handled: remote.handled,
                                                               name: name, sent: sent.snapshot)
        remote.priorDecisions = plan.skipped
        guard Self.onDeviceMayFollowEndpoint(handled: remote.handled, cancelled: remote.cancelled,
                                             createdSomething: remote.createdSomething,
                                             calls: remote.calls),
              CleanupModel.General.isInstalled else { return remote }
        var local = await runAgent(text, selection: selection, followUp: followUp, tier: .onDevice,
                              keyDownApp: keyDownApp)
        local.priorDecisions = plan.skipped + [TraceDecision(
            title: name,
            detail: remote.decision.detail + " The on-device assistant took it next.",
            taken: false)]
        // Both runs happened: what the remote tier read is part of the story too.
        local.calls = remote.calls + local.calls
        local.turns = remote.turns + local.turns
        local.endpoint = remote.endpoint
        return local
    }

    /// The live state, for a generator's check before each turn.
    private func endpointStillOn(_ copied: AgentEndpoint) -> Bool {
        Self.endpointMayStillSend(copied: copied, current: state.agentEndpoint)
    }

    private func toolStillOn(_ copied: ConnectedTool) -> Bool {
        Self.connectedToolMayStillSend(copied: copied, current: state.connectedTool)
    }

    /// A run showed the tool is not what this Test passed on: nothing more is sent until
    /// the Test passes again. Only that Test, so a newer one is left alone.
    private func forgetTest(_ tested: ConnectedTool.Tested) {
        if state.connectedTool.tested == tested { state.connectedTool.tested = nil }
    }

    /// The selection, then `stillOn` asked **after** the wait. The order is the point: a
    /// sign-out, a revoke or a pause during the wait must keep the words on this Mac.
    static func settleThenCheck(_ selectionRead: Task<SelectionContext?, Never>?,
                                stillOn: () -> Bool) async -> (selection: SelectionContext?, stillOn: Bool) {
        let selection = await SelectionCapture.settle(selectionRead)
        return (selection, stillOn())
    }

    /// The one remote tier for a capture, and the rungs skipped on the way: the connected
    /// tool when it is usable now, else the endpoint when it is on, else none.
    ///
    /// - **A tool that is on but not usable** (gone, or a different file from the one its
    ///   Test passed on) is skipped before anything starts, so the endpoint may still run.
    /// - **The endpoint never follows a tool that ran and failed**: two destinations off
    ///   this Mac for one capture are hard to predict, and the waits add up. This is the
    ///   one place to change if that order should change.
    /// - A capture kept local runs no remote tier and says which one it skipped.
    static func remotePlan(tool: ConnectedTool, installed: ConnectedTool.Binary?, endpoint: AgentEndpoint,
                           available: Bool, keptLocal: Bool) -> (tier: AgentTier?, skipped: [TraceDecision]) {
        guard available else { return (nil, []) }
        var skipped: [TraceDecision] = []
        var tier: AgentTier?
        if tool.isActive, let kind = tool.kind {
            if tool.isUsable(installed) {
                tier = kind.tier
            } else {
                skipped.append(TraceDecision(
                    title: kind.name,
                    detail: installed == nil
                        ? "Skipped — \(kind.name) is no longer in ~/.local/bin, /opt/homebrew/bin or "
                            + "/usr/local/bin, so nothing was sent to it."
                        : "Skipped — \(kind.name) changed since its Test passed (an update or a "
                            + "reinstall), so nothing was sent to it. Run the Test again in Settings.",
                    taken: false))
            }
        }
        if tier == nil, endpoint.isActive { tier = .endpoint }
        if keptLocal, let wanted = tier?.remoteName {
            skipped.append(TraceDecision(
                title: wanted,
                detail: "Skipped — a password manager was in front or secure input was on, "
                    + "now or in the capture this follows, so nothing left this Mac.",
                taken: false))
            tier = nil
        }
        return (tier, skipped)
    }

    /// The remote rung after its run, and what the trace keeps of the send. A failed reply
    /// ends the loop with nothing called, which the loop words as "the model answered
    /// without calling a tool": the failure is the real reason, so it leads. A run stopped
    /// before its first request sent nothing, so it keeps no send record.
    static func remoteOutcome(_ decision: TraceDecision, handled: Bool, name: String,
                              sent: EndpointSendTrace) -> (decision: TraceDecision, sent: EndpointSendTrace?) {
        let record = sent.requests > 0 ? sent : nil
        guard let failure = sent.failure, !handled else { return (decision, record) }
        return (TraceDecision(title: name, detail: "\(name) \(failure), so nothing was acted on.", taken: false),
                record)
    }

    /// Whether the on-device tier may take the words after a remote tier gave them
    /// back. Not after an answer, an Escape or a creation (a second copy), and not after
    /// a card the user declined or left to time out: the same question must not come
    /// back from the other tier.
    static func onDeviceMayFollowEndpoint(handled: Bool, cancelled: Bool,
                                          createdSomething: Bool, calls: [ToolCallTrace]) -> Bool {
        !handled && !cancelled && !createdSomething
            && !calls.contains { $0.authorization?.isRefusal == true }
    }

    /// The note or reminder the user refused on its card (a No, a timeout, or an
    /// Escape, which denies the card). The deterministic rung must not save it another
    /// way.
    static func refusedSave(handled: Bool, calls: [ToolCallTrace]) -> ToolCallTrace? {
        guard !handled else { return nil }
        return calls.last { LocalToolCatalog.saves.contains($0.tool) && $0.authorization?.isRefusal == true }
    }

    /// Whether the endpoint copied before the selection wait may still take the
    /// capture: still on, and still agreed to for the same address and API.
    static func endpointMayStillSend(copied: AgentEndpoint, current: AgentEndpoint) -> Bool {
        current.isActive && current.consentKey == copied.consentKey
    }

    /// The same check for the connected tool: still on (a sign-out drops the consent),
    /// still the same tool, and still the same tested version.
    static func connectedToolMayStillSend(copied: ConnectedTool, current: ConnectedTool) -> Bool {
        current.isActive && current.kind == copied.kind && current.tested == copied.tested
    }

    private func runOnDeviceAgent(_ text: String,
                                  selectionRead: Task<SelectionContext?, Never>?,
                                  followUp: FollowUpWindow.Digest?,
                                  keptLocal: Bool,
                                  keyDownApp: SelectionReader.FrontApp?) async -> AgentAttempt {
        // **The assistant's own model, not the cleanup slot.** This gate read
        // `MlxCleanupService.shared.isReady` — S1-mini, the dictation text normalizer
        // — which is a different model with a different download, and it was wrong in
        // both directions once the two split. A user with Smart cleanup off but the
        // assistant model installed had the agent skipped entirely, and was told to
        // turn on Smart cleanup to fix a model that was already sitting on disk. A
        // user with the opposite pair ran the whole loop against a generator that
        // could never answer, and the trace blamed the budget.
        //
        // Installed, not loaded: loading stays inside the loop's budget race
        // (`AgentLoop.liveGenerator` calls `prepareGeneralIfInstalled`), so a cold 2 GB
        // load can still cost this one capture its answer — but it cannot hang the
        // chord, and the next command has a warm model.
        guard CleanupModel.General.isInstalled else {
            return AgentAttempt(handled: false, decision: TraceDecision(
                title: "Agent",
                detail: "Skipped — the assistant model isn't downloaded yet. It starts "
                    + "fetching the first time you use the chord; you can also start it "
                    + "from Settings → Assistant.",
                taken: false))
        }
        // Usually done long before the words are; a hung app costs at most the wait.
        let selection = await SelectionCapture.settle(selectionRead)
        return await runAgent(text, selection: selection, followUp: followUp, tier: .onDevice,
                              keptLocal: keptLocal, keyDownApp: keyDownApp)
    }

    /// One tier's run of the agent, and everything the trace needs from it.
    /// - Parameter keptLocal: this capture had to stay on this Mac; its follow-up does too.
    private func runAgent(_ text: String,
                          selection: SelectionContext?,
                          followUp: FollowUpWindow.Digest?,
                          tier: AgentTier,
                          generateNative: AgentLoop.GenerateNative? = nil,
                          keptLocal: Bool = false,
                          keyDownApp: SelectionReader.FrontApp?) async -> AgentAttempt {
        let agent = CommandAgentService(
            store: state.connectorStore,
            notes: state.notesStore,
            approvals: state.approvals,
            connectorsAllowed: state.connectorAgentEnabled,
            alertStyle: state.reminderDefaultAlertStyle,
            soundName: state.reminderDefaultSound,
            takeNoteAudio: { [weak self] id in self?.takeNoteAudio(for: id) },
            selection: selection,
            followUp: followUp,
            frontApp: keyDownApp,
            memory: state.agentMemory,
            // The hand-off sends text off the Mac, so it is behind the remote tiers'
            // dev flag and its own consent, and never offered to a capture kept local.
            coding: .live(agents: state.agents, folderSetting: state.agentDefaultDirectory,
                          consented: FeatureFlags.agentEndpointAvailable && state.deskHandOffAllowed,
                          staysLocal: keptLocal,
                          // The Crew project is the one the console saved (`pinnedProject`), else
                          // the newest in the events, so the faces need not be on.
                          crewConsented: FeatureFlags.crewAvailable && state.crewHandOffAllowed))
        // The orb shows the thinking figure while the loop runs — the paste is
        // suppressed, so without it the notch sits silent through a multi-second
        // tool call and reads as having dropped the command. `isPolishing` is what
        // holds the band open; `commandAgentRunning` is what stops it captioning the
        // work as a rewrite.
        state.isPolishing = true
        state.commandAgentRunning = true
        state.agentActivity = .thinking
        state.commandAgentTier = tier
        // Its own task so Escape can cancel the loop without cancelling the session.
        // The generation is read before it starts: a sign-out during the run must keep
        // its answer away from the next account.
        let generation = followUps.generation
        let task = Task { [weak self] in
            await agent.run(
                text,
                generate: AgentLoop.liveGenerator(),
                generateNative: generateNative,
                tier: tier,
                // The loop reports; the view model is what writes `AppState`, so the
                // "one writer" rule survives the callback.
                onStep: { step in self?.state.agentActivity = step })
        }
        commandAgentTask = task
        let run = await task.value
        let cancelled = task.isCancelled
        // Only its own handle: a second capture's run keeps the one it set.
        if commandAgentTask == task { commandAgentTask = nil }
        followUps.remember(run, question: text, generation: generation, keptLocal: keptLocal)
        state.isPolishing = false
        state.commandAgentRunning = false
        state.agentActivity = nil
        state.commandAgentTier = .onDevice

        /// Everything the run knows, whatever it decided — so a decline carries the
        /// tool list and the calls that were made, which is exactly what makes it
        /// diagnosable.
        func attempt(handled: Bool, detail: String) -> AgentAttempt {
            AgentAttempt(
                handled: handled,
                decision: TraceDecision(title: tier.remoteName ?? "Agent",
                                        detail: detail, taken: handled),
                toolsOffered: run.toolsOffered,
                connectorsAllowed: run.connectorsAllowed,
                calls: run.calls,
                turns: run.turns,
                answer: run.storableAnswer,
                provenance: run.result?.detail ?? "",
                createdSomething: run.result?.createdSomething ?? false,
                budgetSpent: run.budgetSpent,
                cancelled: cancelled,
                handOff: run.handOff)
        }

        guard let result = run.result else {
            // Named separately from the loop's own reason, because "your connectors
            // weren't on the table" is a *setting*, not a failure of the run, and it
            // is the thing to fix.
            let connectorNote = run.connectorsAllowed
                ? ""
                : " Your connectors weren't offered to it — \u{201C}Let it use your "
                    + "connectors\u{201D} is off in Settings → General."
            return attempt(handled: false, detail: run.declineReason + connectorNote)
        }
        // A draft is the result: the band shows it and waits for the tap that types it.
        if let draft = run.draft {
            presentDraft(draft)
            return attempt(handled: true, detail: Self.agentDetail(run: run, acted: true))
        }
        // The two outcomes get different surfaces, because they're different things.
        // A creation is a checkmark to glance at — it's already durable in Notes &
        // Reminders, and the band is a receipt. An *answer* exists only as long as
        // the band does unless it's put somewhere, so it goes through the answer
        // surface: `activeDaySummary` (whose clock the refresh loop pins while the
        // voice runs, which the confirmation band's does not), `appendAnswer` so it
        // stays readable in Today → Recent answers, and `speakAnswer`.
        guard result.createdSomething else {
            // An answer that repeats the selection is shown and spoken, never logged.
            presentAnswer(question: text, answer: result.answer, provenance: result.detail,
                          logged: run.storableAnswer == result.answer)
            return attempt(handled: true, detail: Self.agentDetail(run: run, acted: false))
        }
        showCommandConfirmation(
            Self.bandLine(result.answer),
            icon: result.icon,
            detail: result.detail,
            window: AppState.commandConfirmationDuration)
        return attempt(handled: true, detail: Self.agentDetail(run: run, acted: true))
    }

    /// One line saying what the agent did, built from the calls it actually made
    /// rather than from the model's own account of itself — the model is exactly the
    /// component this surface exists to check up on.
    private static func agentDetail(run: CommandAgentService.Run, acted: Bool) -> String {
        let tools = run.calls.map(\.tool)
        let named = tools.isEmpty
            ? "no tools"
            : ListFormatter.localizedString(byJoining: Array(Set(tools)).sorted())
        return acted
            ? "Acted on it using \(named)."
            : "Answered from \(named)."
    }

    /// Put an assistant answer on every surface that outlives the band: the notch,
    /// the answer log, and the voice. The single place answers land, whatever asked
    /// for them.
    ///
    /// `showOnNotch` and `speak` are for a Crew task that you typed (`CrewTellMe`): with no notch the answer
    /// goes to the log alone, and the chime goes with the notch. Every other caller shows and speaks.
    private func presentAnswer(question: String, answer: String, provenance: String,
                               logged: Bool = true, showOnNotch: Bool = true, speak: Bool = true) {
        if showOnNotch {
            // The question rides along for the expanded band a long answer opens into
            // (`AppState.shouldShowExpandedAnswer`).
            state.activeDaySummary = DaySummary(
                headline: answer, detail: provenance, events: [], gaps: [], scopedTo: nil,
                question: question)
            state.daySummaryAt = Date()
        }
        // The band's line is truncated and gone in seconds; this is where a long
        // answer stays readable.
        if logged {
            state.appendAnswer(question: question, answer: answer, provenance: provenance)
        }
        guard showOnNotch else { return }
        Feedback.delivered(soundEnabled: state.soundEnabled)
        // No detail: provenance ("From Work Calendar") is chrome worth seeing, not
        // hearing.
        state.daySummaryWasSpoken = speak && speakAnswer(headline: answer, detail: nil)
    }

    /// Clamp the assistant's line to what the band can actually show. The banner is
    /// one line on a surface a few hundred points wide, so a long answer would be cut
    /// mid-word by the notch's clip with nothing to say it had been; an ellipsis at a
    /// word boundary at least admits it. The full artifact is in Notes & Reminders.
    static func bandLine(_ text: String, limit: Int = 58) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        guard trimmed.count > limit else { return trimmed }
        let head = trimmed.prefix(limit)
        let cut = head.lastIndex(of: " ").map { String(head[head.startIndex..<$0]) } ?? String(head)
        return cut.trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Ask the on-device model to classify + extract, but only when it's already
    /// loaded — a command must never block on a cold model download. Returns the
    /// deterministic reading otherwise (so a reminder still lands, just with no
    /// extracted time → the default-time path asks).
    private func classifyIntent(_ text: String, fallback: ClassifiedIntent) async -> ClassifiedIntent {
        // The general model: the classifier parses a structured answer back, which
        // a text normalizer cannot produce.
        await MlxCleanupService.prepareGeneralIfInstalled()
        guard await MlxCleanupService.general.isReady else { return fallback }
        // `generateAgent`, not `clean`, for the same reason `AgentLoop` uses it: this
        // prompt asks for one strict JSON object, and `clean` would prepend the
        // cleanup control line, size the token budget off the *input* length, and
        // chunk a long capture into separately-generated pieces. A truncated or
        // chunk-joined object fails `IntentClassifier.parse`, which reads here as the
        // model having declined — silently, and most often on the longest captures.
        //
        // The reasoning model gets a short clock of its own: this only refines a
        // reading that already files the words, after the agent loop has had its
        // turn, so it is not worth another minute of "Working on it".
        let thinks = await MlxCleanupService.general.loadedThinks
        guard let raw = await MlxCleanupService.general.generateAgent(
                text, systemPrompt: IntentPrompt.system,
                timeoutSeconds: thinks ? IntentPrompt.reasoningTimeoutSeconds : nil),
              let parsed = IntentClassifier.parse(raw)
        else { return fallback }
        return parsed
    }

    /// File a spoken note, keeping **what was said** and **how it sounded** beside
    /// the assistant's tidied version.
    ///
    /// `intent.title`/`intent.body` are the model's rewrite of the capture; the
    /// transcript is the verbatim words. Both are stored because the rewrite is the
    /// useful form and the transcript is the only record of the original — and for a
    /// note filed by voice, "did it hear me right?" is the first question the user
    /// has. The recording answers it without them having to trust either string.
    private func createNote(from intent: ClassifiedIntent, fallbackBody: String, transcript: String) {
        let body = intent.body.isEmpty ? fallbackBody : intent.body
        let id = UUID()
        let audio = takeNoteAudio(for: id)
        state.notesStore.upsertNote(Note(
            id: id,
            title: intent.title,
            body: body,
            transcript: transcript,
            audio: audio))
        // `hasAudio` is the adoption signal for the whole audio tee — a note made
        // from a session too short to record looks the same otherwise.
        Analytics.shared.send(.noteCreated(source: .deterministic, hasAudio: audio != nil))
        showCommandConfirmation("Note saved", icon: "note.text",
                                window: AppState.commandConfirmationDuration)
    }

    /// Hand this session's collected audio to a note, and stop collecting.
    ///
    /// Consuming the writer here is what keeps a single recording from being
    /// attached to two notes if one capture somehow files twice, and it frees the
    /// samples the moment they've been written to disk.
    private func takeNoteAudio(for noteID: UUID) -> NoteAudio? {
        guard let writer = noteAudioWriter else { return nil }
        noteAudioWriter = nil
        // A capture with no real audio (a failed session, or a mic that delivered
        // nothing) gets no recording rather than a zero-length file that renders a
        // dead play button.
        guard writer.durationMs > 200 else { return nil }
        return NoteAudioStore.save(
            wav: writer.wavData(), durationMs: writer.durationMs, for: noteID)
    }

    /// Put a confirmation on the band. Every field is written on every call — they
    /// persist between commands, so a leftover icon or a leftover 10 s window from
    /// the previous answer would otherwise bleed into this one.
    private func showCommandConfirmation(
        _ message: String,
        icon: String,
        detail: String = "Saved to Notes & Reminders",
        window: TimeInterval,
        chime: Bool = true,
        target: NotchTapTarget = .notes
    ) {
        state.commandConfirmation = message
        state.commandConfirmationDetail = detail
        state.commandConfirmationIcon = icon
        state.commandConfirmationWindow = window
        state.commandConfirmationTarget = target
        state.commandConfirmationAt = Date()
        if chime { Feedback.delivered(soundEnabled: state.soundEnabled) }
    }

    private func createReminder(from intent: ClassifiedIntent, fallbackTitle: String) {
        let now = Date()
        let stated = intent.timePhrase.flatMap { RelativeTimeParser.parse($0, now: now) }
        let due = stated ?? Self.defaultReminderDue(now: now)
        let title = intent.title.isEmpty ? fallbackTitle : intent.title
        state.notesStore.upsertReminder(ReminderItem(
            title: title,
            body: intent.body,
            dueDate: due,
            alertStyle: state.reminderDefaultAlertStyle,
            soundName: state.reminderDefaultSound))
        Analytics.shared.send(.reminderCreated(source: .deterministic, repeating: false))
        let when = Self.reminderTimeString(due, now: now)
        // A stated time is set; an unstated one gets a default the user can adjust
        // by tapping the banner (→ Settings → Notes & Reminders).
        showCommandConfirmation(
            stated != nil ? "Reminder set for \(when)" : "Reminder set for \(when) · tap to change",
            icon: "bell.badge.fill",
            window: AppState.commandConfirmationDuration)
    }

    /// Default due time for a reminder whose "when?" wasn't stated (or couldn't be
    /// parsed): one hour out — the same default the manual "Add reminder" uses.
    private static func defaultReminderDue(now: Date) -> Date {
        Calendar.current.date(byAdding: .hour, value: 1, to: now) ?? now.addingTimeInterval(3600)
    }

    /// A short, human due-time label for the confirmation banner: "5:00 PM" today,
    /// "tomorrow 9:00 AM", else "Mon 9:00 AM".
    private static func reminderTimeString(_ date: Date, now: Date) -> String {
        let cal = Calendar.current
        let f = DateFormatter()
        if cal.isDate(date, inSameDayAs: now) {
            f.dateFormat = "h:mm a"
        } else if let tomorrow = cal.date(byAdding: .day, value: 1, to: now),
                  cal.isDate(date, inSameDayAs: tomorrow) {
            f.dateFormat = "'tomorrow' h:mm a"
        } else {
            f.setLocalizedDateFormatFromTemplate("EEE h mm a")
        }
        return f.string(from: date)
    }

    /// Start watching the pasted field for the user's own fix-ups (to grow the
    /// vocabulary). Deferred until after refinement so the baseline is the text
    /// actually on screen, and never armed when nothing was pasted.
    private func armCorrectionLearner(for text: String, hasTarget: Bool) {
        guard hasTarget, state.autoPasteEnabled, state.learnCorrectionsEnabled, !text.isEmpty else { return }
        correctionLearner.watch(injected: text) { [weak self] correction in
            guard let self else { return }
            self.state.learnVocabularyCorrection(
                canonical: correction.typed,
                heard: correction.heard
            )
            // Surface the otherwise-silent addition as a brief notch banner.
            self.state.learnedTerm = correction.typed
            self.state.learnedTermAt = Date()
            self.state.statusMessage =
                "Learned \"\(correction.typed)\" — added to Words to get right."
        }
    }

    /// Reconcile the cleanup model with the `llmCleanupEnabled` toggle. Called
    /// each refresh tick (edge-triggered inside, so it's a no-op unless the
    /// toggle changed): starts the background download on opt-in, frees the
    /// model on opt-out.
    func reconcileCleanupModel() {
        cleanupModelManager.syncWithToggle()
        assistantModelManager.sync()
        assistantModelManager.releaseIfDisabled()
    }

    /// Run the on-device formatting pass on the final transcript when enabled
    /// and available; otherwise return it unchanged. Never throws.
    private func formatFinalTranscript(_ raw: String) async -> String {
        guard state.itnEnabled, !raw.isEmpty,
              FormattingHeuristic.mightNeedFormatting(raw)
        else { return raw }
        let formatter = await TextFormatterProvider.shared.current()
        guard formatter.isAvailable else { return raw }
        // Instant rules need no status; only the LLM pass shows "Formatting…".
        if !formatter.isInstant { state.statusMessage = "Formatting…" }
        return await formatter.format(raw)
    }

    /// The engine half of a start, once the model is ready (`startRecording`). A cancel still
    /// in flight ends first (`cancelTask`).
    func startEngine() async throws {
        await cancelTask?.value
        // The cancelled stream can still speak after the cancel. Its words are not this capture's.
        let generation = captureGeneration
        try await transcriber.start { [weak self] update in
            Task { @MainActor in
                guard let self, generation == self.captureGeneration else { return }
                self.applyTranscriptUpdate(update)
                if update.isConfirmed {
                    self.state.statusMessage = "Receiving confirmed local transcript..."
                } else {
                    self.state.statusMessage = "Receiving live partial transcript..."
                }
            }
        }
    }

    /// Where a cancel came from. Both sources behave the same: the slot, the band and the teardown.
    enum CancelSource {
        /// The x on the live bar (hands-free and toggle mode).
        case bar
        /// Esc while the push-to-talk key is held (`EscapeCancel`, taken by `FnKeyTap`).
        case escape
    }

    /// The x on the bar, or Esc on a held key: throw a live recording away at once. Only `.recording`; a start in
    /// flight is the start Task's to drop (`cancelSession`). The phase is idle before this
    /// returns, so the next press starts at once, and its start waits for the engine's cancel.
    /// It writes no trace row, no history row and no note, and plays no sound. Words the stream
    /// already gave go to one in-memory slot for 10 minutes (`CancelledSlot`), shown 6 s on the band
    /// behind Keep text and always on the tray row, and nowhere else.
    func cancelCapture(source: CancelSource) {
        guard state.phase == .recording else {
            // An Option or Command release reaches the main queue through a monitor, not the tap, so
            // it can stop the capture before this Esc arrives. The tap took the Esc with the key held.
            if source == .escape, state.phase == .stopping { escapeAfterStop = true }
            return
        }
        let salvaged = salvagedStreamingTranscript()
        endCapture()
        state.phase = .idle
        reconcileMediaPlayback()
        // The band holds its own copy for 6 s. The stream's copy goes now.
        rawConfirmedTranscript = ""
        rawVolatileTranscript = ""
        latestHypothesis = ""
        state.resetTranscript()
        state.statusMessage = "Session cancelled."
        Analytics.shared.send(.dictationDiscarded(reason: .cancelled))
        holdCancelled(salvaged)
    }

    /// The words a cancel threw away: the slot and the Keep text band, or the plain "Cancelled" beat
    /// when there are none. An empty cancel leaves an older slot alone.
    private func holdCancelled(_ words: String) {
        if words.isEmpty {
            showCommandConfirmation(
                "Cancelled", icon: "xmark", detail: "", window: AppState.cancelledBeatDuration,
                chime: false, target: .none)
        } else {
            state.cancelledSlot = CancelledSlot(text: words, at: AppClock.now)
            state.cancelledAt = AppClock.now
        }
    }

    /// The synchronous end of a live capture, shared by the x, a cancel and a failure. It stops the
    /// mic, raises `captureGeneration`, takes `pendingAppendTasks` and runs `teardownSession()`
    /// (the latch, the arms, the selection, the note audio, the start time, the level). The engine
    /// cancel runs after, in `cancelTask`. The caller sets the phase in the same step, so the x
    /// finds no live capture while the engine ends (review of PR #130, finding 3).
    private func endCapture() {
        microphoneCapture.stop()
        captureGeneration += 1
        let appends = Array(pendingAppendTasks.values)
        pendingAppendTasks.removeAll()
        teardownSession()
        let previous = cancelTask
        cancelTask = Task { [transcriber] in
            await previous?.value
            for append in appends { await append.value }
            await transcriber.cancel()
        }
    }

    /// Keep text on the cancel band: the words go where undelivered words go, to the clipboard
    /// and the undelivered band, with their own headline.
    func keepCancelledText() {
        guard let text = state.cancelledText else { return }
        state.cancelledAt = nil
        copyToClipboard(text)
        state.undeliveredText = text
        state.undeliveredTitle = "Kept on the clipboard"
        state.undeliveredTranscriptAt = Date()
    }

    /// Copy on the tray row "Cancelled dictation, Copy": the slot's words go to the clipboard, the one
    /// place they leave memory. The slot stays until its 10 minutes end.
    func copyCancelledWords() {
        guard let text = state.cancelledText else { return }
        copyToClipboard(text)
    }

    /// Throw the session away: files nothing, plays no sound. Does nothing when no
    /// session is live (`.idle`, `.failed`) or one is already finishing (`.stopping`).
    func cancelSession() {
        switch state.phase {
        case .idle, .stopping, .failed:
            return
        case .preparingModels:
            // The start Task owns the engine until it ends, so it does the cancel.
            sessionIntent.requestEnd()
        case .recording:
            endCapture()
            state.phase = .idle
            state.statusMessage = "Session cancelled."
        }
    }

    /// The end of the person's press, from any source (key, chord, agent key, tray).
    /// A live recording stops and is transcribed. A recording that has not begun is
    /// marked, and the start Task drops it at its next await. Anything else is not a
    /// session, so there is nothing to end.
    func requestEnd() {
        if state.canStop {
            stopRecording()
        } else if state.phase == .preparingModels {
            sessionIntent.requestEnd()
        }
    }

    /// The one place a session's leftovers are cleared when it ends without a
    /// transcript: a cancel, a failure, or a start dropped before it began. (A stop
    /// consumes the same state into the finalize instead, in `stopRecording`.)
    private func teardownSession() {
        // A latch must not outlive the session it latched.
        hotkeyGestureReset()
        state.handsFreeActive = false
        setCommandArmed(false)
        setAgentArmed(false)
        agentKeyOwnsSession = false
        commandChordOwnsSession = false
        holdWordsForSignIn = false
        _ = selectionCapture.take()
        noteAudioWriter = nil
        recordingStartedAt = nil
        state.audioLevel = 0
        levelEnvelope.reset()
        silenceWatch = SilenceWatch()
        state.silentInputName = nil
        Diagnostics.shared.abandon()
    }

    /// One buffer's raw level, while a recording is live. A change in whether the
    /// microphone is silent reads the input device's name once and sets or clears the
    /// label (`NotchActivity.label`). It sets no device and reads no words.
    private func observeSilence(_ level: Float?) {
        guard state.phase == .recording else { return }
        guard silenceWatch.observe(level: level, at: ProcessInfo.processInfo.systemUptime) else { return }
        state.silentInputName = silenceWatch.isFiring ? AudioInputDevices.currentInputName() : nil
    }

    /// The band for a session that ended with no words. A microphone that sent only
    /// silence names itself and opens Sound settings on a tap. One that had sound, after
    /// a hold of more than 1.5 s, says "Heard nothing" and takes no tap. Anything else
    /// stays quiet, as it always did. No chime: nothing succeeded. Every band passes its
    /// `detail`, so none shows the "Saved to Notes" default.
    func showEmptyEndNotice(silence: SilenceWatch, inputName: String?, sessionDuration: TimeInterval) {
        switch silence.emptyEnd(sessionDuration: sessionDuration) {
        case .noSound:
            showCommandConfirmation(
                SilenceWatch.headline(forInputNamed: inputName ?? ""), icon: "mic.slash",
                detail: "Tap to open Sound settings", window: AppState.failedBannerDuration,
                chime: false, target: .soundSettings)
        case .heardNothing:
            showCommandConfirmation(
                "Heard nothing", icon: "waveform", detail: "",
                window: AppState.heardNothingDuration, chime: false, target: .none)
        case .nothing:
            break
        }
    }

    /// Called by the start Task after each await. When the person already let go, the
    /// Task cancels the engine, tears the session down and goes idle, with no sound.
    /// The phase stays `.preparingModels` until here, so two starts cannot overlap.
    /// shortcut: a press inside the few ms of `transcriber.cancel()` is not picked up,
    /// upgrade if a field report shows a lost second press.
    private func abortStartIfEndRequested() async -> Bool {
        guard sessionIntent.endRequested else { return false }
        let intent = sessionIntent
        await transcriber.cancel()
        teardownSession()
        state.phase = .idle
        state.statusMessage = "Session cancelled."
        // A held key that did nothing needs a word. A tap or a slip does not.
        if intent.droppedAfterDeliberateHold {
            showCommandConfirmation(
                "Not started", icon: "mic.slash", detail: "",
                window: AppState.commandConfirmationDuration, chime: false)
        }
        return true
    }

    private func latchHandsFree() {
        state.handsFreeActive = true
        state.statusMessage = "Hands-free — double-tap again to stop."
    }

    func cancelModelPreparation() {
        preparationTask?.cancel()
        preparationTask = nil

        if let preparingEngine = state.preparingEngine {
            state.preparingEngine = nil
            state.download = nil
            state.statusMessage = "\(preparingEngine.userFacingName) setup cancelled."
        }

        if case .preparingModels = state.phase {
            state.phase = .idle
        }
    }

    func shutdown() {
        correctionLearner.cancel()
        refinementTask?.cancel()
        commandAgentTask?.cancel()
        preparationTask?.cancel()
        microphoneCapture.stop()
        pendingAppendTasks.values.forEach { $0.cancel() }
        pendingAppendTasks.removeAll()
    }

    func enqueueAudioBuffer(_ buffer: AVAudioPCMBuffer, generation: Int) {
        guard generation == captureGeneration else { return }
        Diagnostics.shared.noteAudioBuffer(buffer)
        // Tee the mic into the note recorder. This is *collection*, not a second
        // capture — one tap, and the buffer is already in hand, so nothing here goes
        // near a device or the engine (see the device-juggling prohibitions in
        // `CLAUDE.md`). Bounded so a latched hands-free session can't grow without
        // limit; past the cap the note simply keeps the audio it already has.
        if let writer = noteAudioWriter, writer.durationMs < Self.noteAudioMaxMs {
            writer.append(buffer)
        }
        let id = UUID()
        let task = Task { [transcriber] in
            try? await transcriber.append(buffer)
            return
        }
        pendingAppendTasks[id] = task

        Task { @MainActor in
            await task.value
            pendingAppendTasks[id] = nil
        }
    }

    private func drainPendingAudioBuffers() async {
        let tasks = Array(pendingAppendTasks.values)
        pendingAppendTasks.removeAll()

        for task in tasks {
            await task.value
        }
    }

    func toggleAccessibilityHelp() {
        permissionsManager.openAccessibilitySettings()
    }

    /// - Parameter concealed: mark the item so clipboard-history managers (Raycast,
    ///   Maccy, Paste) skip it and the system does not mirror it via Universal
    ///   Clipboard. True only on the auto-paste path (`pasteViaClipboard`), where the
    ///   transcript lands on the general pasteboard purely to be ⌘V'd and then
    ///   restored — it is never something the user chose to keep, and for an app whose
    ///   promise is "your voice never leaves your Mac" it must not be captured off to
    ///   history or another device. A deliberate copy (the "nowhere to type" fallback,
    ///   an explicit Copy) stays unmarked so the user can still find it. Marker types
    ///   are the nspasteboard.org convention.
    func copyToClipboard(_ text: String, concealed: Bool = false) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if concealed {
            pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        }
    }

    func pasteText(_ text: String) {
        copyToClipboard(text)
        // The user is recovering the text, so retract the "nowhere to paste" hint.
        state.undeliveredTranscriptAt = nil
        guard permissionsManager.accessibilityGranted() else {
            state.statusMessage = "Copied to clipboard. Enable Accessibility for auto-paste."
            return
        }
        // Real ⌘V (text is already on the clipboard) so it lands in web/Electron
        // apps too. Left on the clipboard on purpose — this is a recovery action.
        let keyCode = PasteKeyCode.current()
        Task { [textInjector] in
            await textInjector.pressCommandV(keyCode: keyCode)
        }
    }

    /// The Copy button on the "nowhere to type that" notch hint. Puts the
    /// transcript on the clipboard — the polished wording when the on-device pass
    /// produced one — and leaves the hint up, since the user may still be looking
    /// for somewhere to put it. Falls back to the newest history entry if the
    /// transient text has already been cleared.
    func copyUndeliveredTranscript() {
        let text = state.undeliveredText ?? state.history.first?.text ?? ""
        guard !text.isEmpty else { return }
        copyToClipboard(text)
    }

    /// The Copy on a long answer's band: the answer as the band shows it.
    func copyAnswer() {
        guard let answer = state.activeDaySummary?.headline, !answer.isEmpty else { return }
        copyToClipboard(answer)
    }

    /// Escape, observed by the app's existing Escape monitor. A waiting approval card
    /// is denied and a running assistant loop is stopped (the loop then ends like a
    /// spent budget, so its words are filed rather than lost); with neither, a draft
    /// waiting on the band is dropped (nothing was typed), or else a long answer's
    /// band closes, as its foot says. With none of the three pending it
    /// touches nothing. Returns whether it did any of that, so the caller leaves the
    /// coding-agent bands alone. The meeting stop band comes first and alone: it is what is on
    /// screen (a consent card is never up beside it), and one Escape does one thing.
    @discardableResult
    func handleAssistantEscape() -> Bool {
        if state.notchBand == .meetingStop {
            state.closeMeetingStop()
            return true
        }
        var handled = false
        if state.approvals.pending != nil {
            state.approvals.resolve(.denied)
            handled = true
        }
        if let commandAgentTask {
            commandAgentTask.cancel()
            handled = true
        }
        // Not gated on the two above: Escape always drops a staged draft, even when it
        // also denied a card, so nothing is left waiting to be typed.
        if state.agentDraft != nil {
            clearDraft()
            handled = true
        }
        if !handled, state.shouldShowExpandedAnswer {
            stopSpeaking()
            state.activeDaySummary = nil
            state.daySummaryAt = nil
            state.daySummaryWasSpoken = false
            handled = true
        }
        return handled
    }

    /// Sign-out: nothing the assistant holds for the account that left may reach the
    /// next one. A waiting card is denied, a running loop is stopped, and the follow-up
    /// is forgotten — the window's generation moves too, so a run that finishes after
    /// this cannot leave its answer behind. The endpoint keeps its address and model
    /// but loses its consent and its key: the next account never agreed to send there.
    /// The connected tool loses its consent the same way and keeps its Test.
    func handleSignOut() {
        if state.approvals.pending != nil { state.approvals.resolve(.denied) }
        commandAgentTask?.cancel()
        followUps.clear()
        clearDraft()
        state.agentEndpoint.consentedTo = nil
        AgentEndpoint.setAPIKey(nil)
        state.connectedTool.consentedTo = nil
        state.deskHandOffAllowed = false
        state.crewHandOffAllowed = false
        // The next account must not approve a plan that this one left waiting. A run already in flight may
        // keep going and may still end on a new plan or an answer, which shows for whoever is signed in.
        state.agents.crewRuns.forgetPending()
        // Cancelled words belong to the account that spoke them.
        state.cancelledSlot = nil
        state.cancelledAt = nil
    }

    func pasteLastTranscript() {
        guard let entry = state.history.first else { return }
        pasteText(entry.text)
    }

    func clearAllHistory() {
        state.clearHistory()
    }

    /// The push-to-talk key went down (or a tap started a session). Hold-to-talk
    /// vs. toggle is decided upstream in `HotkeyManager`, which is what knows the
    /// shape of the gesture; by here the intent is unambiguous.
    func handleHotkeyStart() {
        // A press while a start is still in flight, after the last one let go: the new
        // hold owns the session, and the start Task keeps going. Ahead of the engine
        // check below, because the Task's own engine prep sets `preparingEngine`.
        if state.phase == .preparingModels {
            if sessionIntent.endRequested { sessionIntent = SessionIntent() }
            return
        }
        if state.preparingEngine != nil {
            state.statusMessage = "Voice engine is still getting ready."
            return
        }
        if state.canStart {
            startRecording()
        }
    }

    func handleHotkeyStop() {
        requestEnd()
    }

    /// A double-tap latched the running dictation open — it keeps listening with
    /// the key released, until the next double-tap. Only a live recording can be
    /// latched; anything else would leave the notch claiming hands-free with
    /// nothing running. A refused latch also resets the key's gesture, or the
    /// latch would outlive its session and the next tap would read as "stop". A latch that
    /// lands while the recording is still starting is kept, and applied when it begins.
    func handleHotkeyHandsFree() {
        guard state.canStop else {
            if state.phase == .preparingModels {
                sessionIntent.handsFreeRequested = true
            } else {
                hotkeyGestureReset()
            }
            return
        }
        latchHandsFree()
    }

    /// Toggle mode (`holdToTalkEnabled` off): one tap of the key flips the state.
    /// While the recording is still starting, a tap ends it, and the next tap after
    /// that starts it again.
    func handleHotkeyToggle() {
        if state.canStop || (state.phase == .preparingModels && !sessionIntent.endRequested) {
            requestEnd()
        } else {
            handleHotkeyStart()
        }
    }

    func updateHotkey(_ hotkey: HotkeyManager.HotkeyOption) {
        state.hotkey = hotkey
        hotkeyUpdater(hotkey)
    }

    /// The Globe-key tap's state, written only on change (the caller runs on a 0.5 s tick).
    func setFnKeyTapStatus(_ status: FnKeyTapStatus) {
        if state.fnKeyTapStatus != status { state.fnKeyTapStatus = status }
    }

    func selectEngine(_ engine: TranscriberEngine) {
        guard state.selectedEngine != engine else { return }
        state.selectedEngine = engine
        state.download = nil
        state.statusMessage = "Getting voice engine ready..."
        prepareSelectedEngineInBackground()
    }

    /// First-launch / post-auth engine prep. Downloads the voice model only when
    /// it is not already installed at the local path; otherwise loads the
    /// existing install. Safe to call repeatedly — no-ops while the same engine
    /// is already prepared or mid-prep.
    func prepareDefaultEngineOnLaunch() {
        let engine = state.selectedEngine
        if state.preparedEngine == engine { return }
        if state.preparingEngine == engine { return }
        state.statusMessage = engine.isInstalled
            ? "Loading voice engine..."
            : "Downloading voice engine..."
        prepareSelectedEngineInBackground()
    }

    // MARK: Ready notice

    /// Setup closed before the speech files were ready: one line at the notch
    /// says so once they are. A failed prep keeps it armed for the next attempt.
    func armReadyNotice() {
        readyNoticeArmed = true
    }

    /// Something above the notice holds the band. Called on every such tick; it
    /// writes nothing to `state`, only the start of the hold, once.
    func holdReadyNotice(now: Date = Date()) {
        guard state.readyNoticeAt != nil else { return }
        readyNoticeHold.hold(at: now)
    }

    /// The band is free again: the notice's clock moves forward by the time
    /// held, so it still gets its full time on screen. A no-op when not held.
    func resumeReadyNotice(now: Date = Date()) {
        guard let shownAt = state.readyNoticeAt,
              let moved = readyNoticeHold.resume(shownAt: shownAt, at: now)
        else { return }
        state.readyNoticeAt = moved
    }

    /// The notice has had its time on screen.
    func dropReadyNotice() {
        readyNoticeHold = ReadyNoticeHold()
        if state.readyNoticeAt != nil { state.readyNoticeAt = nil }
    }

    func prepareSelectedEngineInBackground() {
        let engine = state.selectedEngine
        guard state.preparedEngine != engine, state.preparingEngine != engine else { return }

        // A prior background prep may have left the phase in `.failed`; clear it
        // so the retry starts from a clean state (the recording path never hits
        // this method, so we won't stomp on a `.preparingModels`/`.recording` phase).
        if case .failed = state.phase {
            state.phase = .idle
        }

        preparationTask?.cancel()
        preparationTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.prepareEngine(engine)
            } catch {
                guard !Task.isCancelled else { return }
                await self.handlePreparationFailure(error, engine: engine)
            }
        }
    }

    func handleFailure(_ error: Error) async {
        // Read before the cancel and the teardown. Only a live recording has words.
        let salvaged = state.phase == .recording ? salvagedStreamingTranscript() : ""
        // A session that never produced a transcript can't be a command, so its arms and latch die
        // here and the notch stops claiming one is in flight. The phase changes in this same step,
        // before the engine await, so the x cannot end this session a second time.
        endCapture()
        // Access turned off is not a failure of ours, so it gets no red "Failed"
        // line: the band names the cause and a tap opens the Privacy pane.
        if case MicrophoneCaptureService.CaptureError.permissionDenied = error {
            state.phase = .idle
            state.statusMessage = "Microphone access is off."
            showCommandConfirmation(
                "Microphone access is off", icon: "mic.slash", detail: "Tap to open Settings",
                window: AppState.failedBannerDuration, chime: false,
                target: .microphoneSettings)
        } else if !salvaged.isEmpty {
            // Words the stream already gave go to the undelivered band, which says the dictation
            // failed. Idle, not `.failed`: that band shows only at idle.
            state.phase = .idle
            state.statusMessage = "Transcription failed: \(error.localizedDescription)"
            copyToClipboard(salvaged)
            state.undeliveredText = salvaged
            state.undeliveredTitle = "Dictation failed"
            state.undeliveredTranscriptAt = Date()
        } else {
            state.phase = .failed(error.localizedDescription)
            state.failedAt = Date()
            state.statusMessage = "Transcription failed: \(error.localizedDescription)"
            scheduleFailedReset()
        }
        await cancelTask?.value
    }

    /// After a failure has been on screen for `failedBannerDuration`, quietly
    /// return to idle so the notch retracts instead of showing a stuck glyph.
    /// Guarded so a new recording (which flips the phase itself) isn't clobbered.
    private func scheduleFailedReset() {
        failedResetTask?.cancel()
        let failedStamp = state.failedAt
        failedResetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(AppState.failedBannerDuration * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            // Only reset if this is still the same failure (no new session began).
            if case .failed = self.state.phase, self.state.failedAt == failedStamp {
                self.state.phase = .idle
                self.state.failedAt = nil
            }
        }
    }

    private func handlePreparationFailure(_ error: Error, engine: TranscriberEngine) async {
        await MainActor.run {
            if self.state.preparingEngine == engine {
                self.state.preparingEngine = nil
                self.state.download = nil
            }
            self.state.phase = .failed(error.localizedDescription)
            self.state.statusMessage = "Couldn't get the voice engine ready. Check your connection and try again."
        }
    }

    private static func detailText(for snapshot: DownloadProgress) -> String {
        switch snapshot.phase {
        case .listing:
            return "Checking voice engine..."
        case .downloading(let completedFiles, let totalFiles):
            if totalFiles > 0 {
                return "Downloading voice engine (\(completedFiles)/\(totalFiles))..."
            }
            return "Downloading voice engine..."
        case .compiling:
            return "Optimizing voice engine..."
        }
    }

    private func prepareSelectedEngineIfNeeded() async throws {
        let engine = state.selectedEngine
        if state.preparedEngine == engine { return }
        try await prepareEngine(engine)
    }

    private func prepareEngine(_ engine: TranscriberEngine) async throws {
        if state.preparedEngine == engine { return }

        state.preparingEngine = engine
        state.download = nil
        state.usingFallbackModelSource = false
        state.statusMessage = engine.isInstalled
            ? "Loading voice engine..."
            : "Downloading voice engine..."

        await installModelsFromMirror(engine)
        try await transcriber.prepareModels { [weak self] snapshot in
            Task { @MainActor in
                guard let self, self.state.preparingEngine == engine else { return }
                let detail = Self.detailText(for: snapshot)
                // If the mirror fell through, FluidAudio is now pulling from
                // HuggingFace — say so, so a slow download is explained.
                let shown = self.state.usingFallbackModelSource ? "\(detail) (backup source)" : detail
                self.state.download = ModelDownloadSnapshot(
                    fractionCompleted: snapshot.fractionCompleted,
                    detail: shown
                )
                self.state.statusMessage = shown
            }
        }

        guard !Task.isCancelled else { return }
        Log.modelPrep.notice("Voice engine ready (\(engine.displayName, privacy: .public))")
        Task {
            let formatter = await TextFormatterProvider.shared.current()
            Log.formatter.notice("formatter: \(String(describing: type(of: formatter)), privacy: .public)")
            await formatter.prewarm()
        }
        state.preparedEngine = engine
        state.preparingEngine = nil
        state.download = nil
        state.usingFallbackModelSource = false
        state.statusMessage = "Voice engine ready."
        if readyNoticeArmed {
            readyNoticeArmed = false
            readyNoticeHold = ReadyNoticeHold()
            state.readyNoticeTypingOn = permissionsManager.accessibilityGranted()
            state.readyNoticeAt = Date()
        }

        // Warm the mic graph now (once, at launch) so the first push-to-talk
        // doesn't pay the cold Core Audio start that was clipping first words.
        // Only if the user already granted mic access — never prompt from here.
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
            microphoneCapture.prewarm()
        }
        // Keep it warm across AirPods connect/disconnect, which otherwise stales
        // the launch-time warm and brings the ~500ms cold start back.
        microphoneCapture.startAutoRewarm()
    }

    /// Prefer the fast R2 model mirror (accurate %, free egress); on any
    /// failure fall through so FluidAudio downloads from HuggingFace as before.
    private func installModelsFromMirror(_ engine: TranscriberEngine) async {
        do {
            try await ModelInstaller.installIfNeeded(engine) { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.state.preparingEngine == engine else { return }
                    self.state.usingFallbackModelSource = false
                    self.state.download = ModelDownloadSnapshot(
                        fractionCompleted: progress.fractionCompleted,
                        detail: progress.detail
                    )
                    self.state.statusMessage = progress.detail
                }
            }
        } catch {
            // The mirror is down/stalled even after retries; FluidAudio's
            // prepareModels will now download from HuggingFace (slower). Make it
            // loud (persisted log) and visible (status), never a silent freeze.
            Log.modelPrep.error(
                "R2 mirror unavailable for \(engine.displayName, privacy: .public) after retries; falling back to HuggingFace: \(error.localizedDescription, privacy: .public)")
            await MainActor.run {
                guard self.state.preparingEngine == engine else { return }
                self.state.usingFallbackModelSource = true
                self.state.statusMessage = "Mirror unavailable — downloading from backup source (slower)…"
            }
        }
    }

    func applyTranscriptUpdate(_ update: StreamingTranscriptUpdate) {
        if update.isConfirmed, !update.confirmedText.isEmpty {
            Diagnostics.shared.noteFirstConfirmed()
            rawConfirmedTranscript = TranscriptMerger.mergedConfirmed(
                current: rawConfirmedTranscript,
                new: update.confirmedText
            )
            state.transcript.latestConfirmed = filterFillersIfEnabled(rawConfirmedTranscript)
        }

        if !update.partialText.isEmpty { Diagnostics.shared.noteFirstPartial() }
        // Keep the full volatile window for salvage; the pill preview can use
        // the shorter latest hypothesis for snappier live feedback.
        rawVolatileTranscript = update.partialText
        latestHypothesis = !update.latestText.isEmpty ? update.latestText : update.partialText
        refreshLiveTranscriptDisplay()
    }

    /// Put the live text on the notch.
    ///
    /// One track feeds this, and it says nothing for its first
    /// `chunkSeconds + rightContextSeconds` of audio (13 s as shipped) — a shorter
    /// dictation shows no words until the key comes up. That is deliberate: the
    /// low-latency second track that used to fill the gap was removed.
    private func refreshLiveTranscriptDisplay() {
        state.transcript.latestConfirmed = filterFillersIfEnabled(rawConfirmedTranscript)
        state.transcript.latestPartial = filterFillersIfEnabled(
            TranscriptMerger.partialRemainder(
                partialText: latestHypothesis,
                confirmedText: rawConfirmedTranscript
            )
        )
    }

    /// What streaming already produced (confirmed + current volatile window) —
    /// the last-resort fallback if the transcriber itself couldn't return text.
    private func salvagedStreamingTranscript() -> String {
        TranscriptMerger.bestEffort(
            confirmed: rawConfirmedTranscript,
            volatile: rawVolatileTranscript
        )
    }

    private func filterFillersIfEnabled(_ text: String) -> String {
        state.removeFillerWordsEnabled ? FillerWordFilter.clean(text) : text
    }

    /// Snapshot of the knobs that frame a diagnostics session (no-op build ignores it).
    private func makeDiagnosticsContext() -> SessionTrace.Context {
        SessionTrace.Context(
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
            engine: state.selectedEngine.rawValue,
            fillerFilter: state.removeFillerWordsEnabled,
            llmCleanup: state.llmCleanupEnabled,
            itn: state.itnEnabled,
            holdToTalk: state.holdToTalkEnabled,
            pasteOutcome: nil)
    }

    /// When the optional qwen polish runs relative to the paste, given the paste
    /// path. Web/Electron computes polish *before* the ⌘V; native pastes the
    /// deterministic text then refines in place *after*. Off (or no delivery) is
    /// `none`.
    private func polishTiming(for pasteOutcome: String) -> String {
        guard state.llmCleanupEnabled else { return "none" }
        switch pasteOutcome {
        case "web", "terminal": return "beforePaste"
        case "native", "clipboard", "noAccessibility": return "afterPaste"
        default: return "none"   // historyOnly / empty — nothing pasted
        }
    }

    /// Paste the finished transcript and set up polish, choosing the mechanism by
    /// what the focused field allows:
    ///  - **Native, Accessibility-readable field:** instant keystroke paste of the
    ///    deterministic text, then a background in-place refine (`scheduleRefinement`)
    ///    edits it to the polished version — the user never waits.
    ///  - **Web / Electron field (AX can't see it):** we can't safely edit in place,
    ///    so compute the polish *first* and paste the final text once with a real
    ///    ⌘V. Polish still applies; the only cost is the LLM's brief latency.
    ///  - **No editable focus:** copy to the clipboard and hint ⌘V; polish the
    ///    history entry in the background.
    /// Delivers the transcript and reports, for diagnostics, both the paste route
    /// (`noAccessibility` / `native` / `clipboard` / `web` / `terminal`) and the text that was
    /// *actually* pasted. Only the web path differs from the deterministic input —
    /// it pastes the polished text — but returning it keeps the trace honest
    /// instead of always recording the pre-polish string.
    @discardableResult
    private func pasteFinal(_ deterministic: String,
                            entryID: UUID?,
                            traceID: UUID?) async -> (outcome: String, pasted: String) {
        guard permissionsManager.accessibilityGranted() else {
            copyToClipboard(deterministic)
            // Nothing was typed anywhere, so this needs the same visible recovery
            // as the no-text-field case: the words on the band plus a Copy button.
            state.undeliveredText = deterministic
            state.undeliveredNeedsAccessibility = true
            state.undeliveredTranscriptAt = Date()
            state.statusMessage = "Copied to clipboard, press ⌘V. Enable Accessibility for auto-paste."
            scheduleRefinement(pasted: deterministic, entryID: entryID, traceID: traceID, target: nil)
            return ("noAccessibility", deterministic)
        }

        // Terminals (Ghostty, Warp, Terminal.app, iTerm, …) always have a real
        // paste destination — the shell — but don't advertise it through AX the
        // way a native field does. GPU/custom terminals expose no caret (so they'd
        // be misread as "nowhere to type" below) and AppKit terminals report
        // `AXTextArea` (so they'd take the per-char inject path, which terminals
        // drop). Both honor a real ⌘V, so route any terminal straight to that path
        // and skip the AX-role branches. See `TerminalApps`.
        let isTerminal = TerminalApps.frontmostIsTerminal()

        if !isTerminal, let editable = FocusedElementInspector.editableTarget() {
            await textInjector.inject(deterministic)
            state.statusMessage = "Finished local transcription and pasted at cursor."
            scheduleRefinement(pasted: deterministic, entryID: entryID, traceID: traceID, target: editable)
            return ("native", deterministic)
        }

        if !isTerminal, FocusedElementInspector.focusHasNoTextTarget() {
            copyToClipboard(deterministic)
            state.undeliveredText = deterministic
            state.undeliveredTranscriptAt = Date()
            state.statusMessage = "No text field found. Copied to clipboard, press ⌘V to paste."
            scheduleRefinement(pasted: deterministic, entryID: entryID, traceID: traceID, target: nil)
            return ("clipboard", deterministic)
        }

        // Terminal / Web / Electron: Accessibility can't (safely) read the field,
        // so in-place refine isn't safe. Polish up front (best-effort — nil keeps
        // the deterministic text), then paste the final result once with a real
        // ⌘V, which these apps honor. This is how polish reaches WhatsApp, Slack,
        // browsers, and the shell.
        if state.llmCleanupEnabled { state.statusMessage = "Polishing\u{2026}" }
        let attempt = await llmRefined(deterministic)
        let finalText = attempt.text ?? deterministic
        // This path polishes *before* the paste, so an accepted rewrite is what
        // landed — there is no in-place edit that can fail, and the record needs no
        // restamping.
        if let traceID { state.traces.attachPolish(traceID, attempt.trace) }
        // Secure Keyboard Entry (Terminal's menu, or any focused password field)
        // makes the WindowServer swallow the synthesized ⌘V too. A blind paste
        // would fail *and* `pasteViaClipboard` would then restore the old clipboard
        // out from under the user — so leave the transcript on the clipboard for a
        // manual ⌘V and say why nothing landed.
        if isTerminal, TerminalApps.secureKeyboardEntryEnabled() {
            copyToClipboard(finalText)
            state.undeliveredText = finalText
            state.undeliveredTranscriptAt = Date()
            state.statusMessage = "Secure Keyboard Entry is on — auto-paste blocked. "
                + "Turn it off (Terminal: Shell → Secure Keyboard Entry), or press ⌘V. "
                + "Text is on the clipboard."
        } else {
            await pasteViaClipboard(finalText)
            state.statusMessage = "Finished local transcription and pasted at cursor."
        }
        if finalText != deterministic {
            if let entryID { state.updateHistoryText(entryID, to: finalText) }
            // The polish happened *before* this paste, so the words that landed
            // are already the good ones — show them so the rewrite is visible.
            notePolished(finalText)
        }
        return (isTerminal ? "terminal" : "web", finalText)
    }

    /// Paste `text` with a real ⌘V — a system paste that lands in web/Electron
    /// apps, unlike synthesized per-character key events. Snapshots every item and type on
    /// the clipboard first (`PasteboardSnapshot`), and puts them back 600 ms after the ⌘V
    /// — but only when `changeCount` is still the one our own write left, so a copy the
    /// person made in the meantime is never clobbered. One paste at a time: a second call
    /// waits for the first to finish restoring before it snapshots.
    private func pasteViaClipboard(_ text: String) async {
        let earlier = pendingPaste
        let paste = Task { [self] in
            await earlier?.value
            await pasteOnce(text)
        }
        pendingPaste = paste
        await paste.value
    }

    private func pasteOnce(_ text: String) async {
        let pasteboard = NSPasteboard.general
        // Before anything is written: afterwards it would be the transcript that gets saved.
        let snapshot = PasteboardSnapshot.capture(from: pasteboard)
        copyToClipboard(text, concealed: true)
        let ours = pasteboard.changeCount
        await textInjector.pressCommandV(keyCode: PasteKeyCode.current())
        try? await Task.sleep(nanoseconds: 600_000_000)
        snapshot.restore(to: pasteboard, ifChangeCountIs: ours)
    }
}

/// The Ready notice's paused clock. A hold stores its start once and the resume
/// returns the shown-at time moved forward by the time held, so a hold of any
/// length is one write to `AppState`, at its end. Pure, so that is testable.
struct ReadyNoticeHold {
    private(set) var heldAt: Date?

    mutating func hold(at now: Date) {
        if heldAt == nil { heldAt = now }
    }

    /// The shown-at time moved forward by the hold, or nil when nothing was held.
    mutating func resume(shownAt: Date, at now: Date) -> Date? {
        guard let heldAt else { return nil }
        self.heldAt = nil
        return shownAt.addingTimeInterval(now.timeIntervalSince(heldAt))
    }
}
