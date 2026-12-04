import AppKit
import ApplicationServices
import EventKit
import Foundation
import Observation

/// Meeting notes end to end: notice a call, offer to take notes, record, and
/// file a note with the summary, the local transcript and the recording.
///
/// Lives on `AppState` (`state.meetings`) like `agents` and `now`, and starts
/// dormant: `start(state:)` runs post-auth, so `swift test` and the snapshot
/// renderer never poll Core Audio. The notch reads `prompt` and `readyNote`;
/// the live window reads `session`.
@MainActor
@Observable
final class MeetingController {
    /// A call that was just detected and that we are offering to take notes for.
    private(set) var prompt: DetectedCall?
    /// Not observed: `holdBannerClocks` moves these every tick, and the views read
    /// the observed `prompt` and `readyNoteTitle`, which change with them.
    @ObservationIgnored private(set) var promptAt: Date?
    /// The meeting being recorded, if any.
    private(set) var session: MeetingSession?
    /// True while the notes pass runs after a meeting ends.
    var isWritingNotes: Bool { notesInFlight > 0 }
    /// Counted, not a Bool: a second meeting can end while the first is still writing.
    private(set) var notesInFlight = 0
    /// The note filed for the last meeting, announced once on the notch.
    private(set) var readyNoteTitle: String?
    @ObservationIgnored private(set) var readyAt: Date?
    /// Why the last start failed, shown in the live window and Settings.
    private(set) var lastError: String?

    /// How long the "meeting detected" banner stays down if it is not answered.
    static let promptDuration: TimeInterval = 20
    static let readyDuration: TimeInterval = 8
    static let pollInterval: TimeInterval = 2

    @ObservationIgnored private weak var state: AppState?
    @ObservationIgnored private var detector = CallDetector()
    /// True after a `.started` that could not be offered, because a meeting was
    /// running or detection was off. The detector still follows that call, so it
    /// does not fire again during the meeting. `apply` resets the detector once the
    /// meeting is over, and the call is offered if it is still on the mic.
    @ObservationIgnored private var droppedStart = false
    /// The last mic line and call line written to the log. A line is written only
    /// when it changes, so the poll leaves no trace per tick.
    @ObservationIgnored private var loggedMic: String?
    @ObservationIgnored private var loggedWatch: String?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var polling = false
    /// The account that was signed in when the running meeting started. A sign-out
    /// can empty `notesStore` before the meeting ends, and the note still belongs here.
    @ObservationIgnored private var sessionUserID: String?
    @ObservationIgnored private lazy var window = MeetingLiveWindow(controller: self)
    /// What every Start button calls: the live window, the notch offer, the
    /// Meetings page and Today. The App layer sets it to its gated start, the
    /// tray's path: sign-in, then setup's capture gate, then `takeNotes()`. Until
    /// it is set it does nothing, so a button cannot start a recording past the gate.
    @ObservationIgnored var requestNotes: () -> Void = {}

    var isRecording: Bool { session != nil }

    /// Capture sessions whose mic and call tap are still closing. `stopNotes` clears
    /// `session` at once, but `MeetingSession.stop` takes seconds to flush both
    /// sides, and the mic is open for all of it. Counted, like `notesInFlight`.
    private(set) var captureClosing = 0
    /// When the earliest still-closing capture began, so the notch's minutes keep
    /// counting until the capture is closed. Not observed: it changes with
    /// `captureClosing`, which is.
    @ObservationIgnored private var closingStartedAt: Date?

    /// **A capture session exists.** True from the moment the session is made until
    /// `session.stop` has returned, which is not the same as `isRecording`: that one
    /// drops when Stop is pressed, and the notch and the tray used to go dark with the
    /// mic still open. They read this. It ends before the notes are written, because
    /// the note is not capture.
    var holdsCapture: Bool { session != nil || captureClosing > 0 }

    /// When the capture the notch shows began. Nil when `holdsCapture` is false.
    var captureStartedAt: Date? { session?.startedAt ?? closingStartedAt }

    var showsPrompt: Bool {
        guard let promptAt, prompt != nil, session == nil else { return false }
        return Date().timeIntervalSince(promptAt) < Self.promptDuration
    }

    var showsReady: Bool {
        guard let readyAt, readyNoteTitle != nil else { return false }
        return Date().timeIntervalSince(readyAt) < Self.readyDuration
    }

    // MARK: - Lifecycle

    func start(state: AppState) {
        guard FeatureFlags.meetingNotesAvailable, timer == nil else { return }
        self.state = state
        // A quit or a crash mid-meeting leaves both sides of the call in the
        // temporary folder; nothing else would ever remove them.
        Task.detached(priority: .utility) { MeetingAudioRecorder.removeLeftovers() }
        let timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // Three inputs decide what a call can show: the setting, the Accessibility
        // grant (browser tab titles) and Calendar access (the calendar fallback).
        // A missing input explains a call that left no trace.
        let enabled = state.meetingDetectionEnabled
        let accessibility = AXIsProcessTrusted()
        let calendar = Self.calendarAccessName()
        Log.meetings.notice("detection started enabled=\(enabled) accessibility=\(accessibility) calendar=\(calendar, privacy: .public)")
    }

    /// The Calendar permission as a word, for the log only.
    nonisolated private static func calendarAccessName() -> String {
        let status = EKEventStore.authorizationStatus(for: .event)
        switch status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .fullAccess: return "fullAccess"
        case .writeOnly: return "writeOnly"
        default: return "status \(status.rawValue)"
        }
    }

    /// The quit gate for `applicationShouldTerminate`. A meeting in progress is
    /// asked about, because quitting used to delete it without a word. On
    /// `.terminateLater`, `finish` runs exactly once and must answer the quit.
    func confirmQuit(finish: @escaping @MainActor () -> Void) -> NSApplication.TerminateReply {
        guard session != nil else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "A meeting is being recorded"
        alert.informativeText = "Stop and save the notes before quitting? Quitting without saving deletes the recording."
        alert.addButton(withTitle: "Stop and save notes")
        alert.addButton(withTitle: "Quit without saving")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let writing = stopNotes()
            // The placeholder note is already filed, so a stalled notes pass must not
            // hold the quit: reply once, from whichever finishes first.
            var replied = false
            let reply = {
                guard !replied else { return }
                replied = true
                finish()
            }
            Task {
                await writing?.value
                // Every path of the notes task ends here, including a failed write.
                reply()
            }
            Task {
                try? await Task.sleep(nanoseconds: 90_000_000_000)
                reply()
            }
            return .terminateLater
        case .alertSecondButtonReturn:
            return .terminateNow  // `applicationWillTerminate` discards the tracks
        default:
            return .terminateCancel
        }
    }

    /// Sign-out: stop watching for calls and drop the offer. A running meeting is
    /// left alone, as `stop()` would cancel it. The person ends it from the tray,
    /// Today or the live window. `start(state:)` begins the poll again on sign-in.
    // shortcut: with the poll stopped, a call ending no longer stops a meeting that
    // was left running through a sign-out. Upgrade if people sign out mid-meeting.
    func stopDetection() {
        timer?.invalidate()
        timer = nil
        forgetCall()
        dismissPrompt()
        Log.meetings.notice("detection stopped")
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let session {
            self.session = nil
            Task { await session.cancel() }
        }
    }

    /// The app is quitting. There is no time left to mix or transcribe, so the
    /// recording is dropped rather than left in the temporary folder.
    func discardForTermination() {
        timer?.invalidate()
        timer = nil
        session?.discardForTermination()
        session = nil
    }

    /// Keep the banners' clocks still while something else holds the notch, so
    /// they count only time on screen — the `dueReminderAt` shape. An offer that
    /// ran out behind a dictation was never made. Called from the refresh tick.
    /// Only a window still running is held: `prompt` and `readyNoteTitle` outlive
    /// their windows, and holding those would bring an old banner back.
    func holdBannerClocks(now: Date = Date()) {
        if showsPrompt { promptAt = now }
        if showsReady { readyAt = now }
    }

    // MARK: - Detection

    private func poll() {
        // An offer nobody answered is over: a later start by hand must not inherit
        // its app family and calendar title.
        if prompt != nil, !showsPrompt, session == nil { dismissPrompt() }
        guard let state, !polling else { return }
        // Off: still watch an active recording so it can stop by itself, but
        // offer nothing new. A call followed from before is forgotten, so turning
        // detection on again offers a call that is still on the mic.
        guard state.meetingDetectionEnabled || session != nil else {
            forgetCall()
            return
        }
        polling = true
        let calendarTitle = Self.calendarMeetingTitle(in: state.now.events, at: Date())
        Task.detached(priority: .utility) { [weak self] in
            let evidence = Self.gatherEvidence(calendarTitle: calendarTitle)
            await self?.apply(evidence)
        }
    }

    nonisolated private static func gatherEvidence(calendarTitle: String?) -> CallEvidence {
        let ids = AudioOutputActivity.runningInputBundleIDs()
        var titles: [String: [String]] = [:]
        for id in ids where MeetingAppCatalog.isBrowser(id) {
            guard let family = MeetingAppCatalog.family(of: id), titles[family] == nil else { continue }
            titles[family] = BrowserMeetingProbe.windowTitles(family: family)
        }
        // A second process-list read, paid only when it can change the answer: an
        // app that records voice messages is on the mic (a call plays the other
        // side, a message does not), or a browser is on the mic (a tab title may
        // not name the call, but sound from the browser does).
        let needsOutput = ids.contains {
            MeetingAppCatalog.isBrowser($0)
                || (MeetingAppCatalog.family(of: $0).map(MeetingAppCatalog.voiceMessageApps.contains) ?? false)
        }
        return CallEvidence(
            micBundleIDs: ids, browserTitles: titles, calendarTitle: calendarTitle,
            outputBundleIDs: needsOutput ? AudioOutputActivity.runningOutputBundleIDs() : [])
    }

    private func apply(_ evidence: CallEvidence) {
        polling = false
        // A sign-out can stop detection while the evidence is being read.
        guard let state, timer != nil else { return }
        let busy = session != nil
        // A call that began during a meeting was dropped. The meeting is over, so
        // follow the call again: the next `.started` offers it if it is still on
        // the mic.
        if droppedStart, !busy {
            detector.reset()
            droppedStart = false
        }
        let ignored = Set(state.meetingIgnoredApps)
        let wasActive = detector.active
        let event = detector.update(evidence, ignoring: ignored, now: Date())
        logChanges(evidence)
        switch event {
        case .started(let call):
            // Logged before the guard: a call that is dropped must leave a trace.
            // No call is merged into a meeting that was started by hand.
            let enabled = state.meetingDetectionEnabled
            Log.meetings.notice("call event started name=\(call.name, privacy: .public) family=\(call.bundleFamily, privacy: .public) session=\(busy) enabled=\(enabled)")
            guard !busy, enabled else {
                droppedStart = true
                return
            }
            Log.meetings.notice("call detected: \(call.name, privacy: .public)")
            prompt = call
            promptAt = Date()
        case .ended:
            let enabled = state.meetingDetectionEnabled
            Log.meetings.notice("call event ended name=\(wasActive?.name ?? "unknown", privacy: .public) family=\(wasActive?.bundleFamily ?? "unknown", privacy: .public) session=\(busy) enabled=\(enabled)")
            droppedStart = false
            prompt = nil
            promptAt = nil
            // Only a meeting that started from detection ends from detection. One
            // started by hand runs until the user stops it.
            if let session, !session.call.bundleFamily.isEmpty {
                stopNotes()
            }
        case nil:
            break
        }
    }

    /// Writes the mic holders and the call state, each only when it differs from
    /// the last line. Window titles are never written: they can hold private text.
    private func logChanges(_ evidence: CallEvidence) {
        let mic = Set(evidence.micBundleIDs.map { $0.isEmpty ? "(no bundle)" : $0 })
            .sorted().joined(separator: ", ")
        if mic != loggedMic {
            loggedMic = mic
            let shown = mic.isEmpty ? "none" : mic
            Log.meetings.notice("mic holders: \(shown, privacy: .public)")
        }
        let active = detector.active?.name ?? "none"
        let candidate = detector.candidate?.name ?? "none"
        let skipped = detector.notes.joined(separator: "; ")
        let watch = "active=\(active) candidate=\(candidate) skipped=[\(skipped)]"
        if watch != loggedWatch {
            loggedWatch = watch
            Log.meetings.notice("call watch \(watch, privacy: .public)")
        }
    }

    /// Stop following any call, and write the next log lines even if they match the
    /// last ones.
    private func forgetCall() {
        detector.reset()
        droppedStart = false
        loggedMic = nil
        loggedWatch = nil
    }

    /// The calendar event happening now, latest-started first — a standup inside
    /// a long focus block is the one you are in.
    nonisolated static func calendarMeetingTitle(in events: [DayEvent], at now: Date) -> String? {
        events
            .filter { !$0.isAllDay && $0.start <= now && $0.end > now }
            .max { $0.start < $1.start }?
            .title
    }

    // MARK: - Actions (notch banner, tray, live window)

    func dismissPrompt() {
        prompt = nil
        promptAt = nil
    }

    /// "Never for Slack": the family is stored and never offered again.
    func ignorePromptApp() {
        guard let family = prompt?.bundleFamily, !family.isEmpty, let state else { return }
        if !state.meetingIgnoredApps.contains(family) {
            state.meetingIgnoredApps.append(family)
        }
        dismissPrompt()
    }

    /// Start taking notes for the detected call, or for an unnamed meeting when
    /// started by hand.
    func takeNotes() {
        guard session == nil, let state else { return }
        let call = prompt ?? DetectedCall(
            name: "Meeting", bundleFamily: "",
            calendarTitle: Self.calendarMeetingTitle(in: state.now.events, at: Date()))
        dismissPrompt()
        lastError = nil
        let session = MeetingSession(call: call, glossary: state.customVocabulary)
        self.session = session
        sessionUserID = state.notesStore.currentUserID
        window.show()
        Task {
            do {
                try await session.start()
            } catch {
                Log.meetings.error("meeting start failed: \(error.localizedDescription, privacy: .public)")
                // Stopped while it was still starting: the user already has their
                // answer, and `stop` owns the teardown (`cancel` is a no-op then).
                if self.session === session {
                    lastError = error.localizedDescription
                    self.session = nil
                }
                await session.cancel()
            }
        }
    }

    /// Stops the meeting and files the note. The returned task finishes when the
    /// notes pass does; nil when nothing was recording.
    @discardableResult
    func stopNotes() -> Task<Void, Never>? {
        guard let session, let state else { return nil }
        self.session = nil
        // Same step as `session = nil`: there is no frame where neither holds.
        captureClosing += 1
        closingStartedAt = closingStartedAt ?? session.startedAt
        notesInFlight += 1
        let store = state.notesStore
        let ownerID = sessionUserID
        let noteID = UUID()
        let title = Self.noteTitle(for: session.call, startedAt: session.startedAt)
        return Task {
            defer { notesInFlight -= 1 }
            let (transcript, audio) = await session.stop(noteID: noteID)
            // The mic and the call tap are closed. Lowered here and not at the end of
            // note filing, which runs a model for a minute with nothing recording.
            captureClosing -= 1
            if captureClosing == 0 { closingStartedAt = nil }
            let ownNotes = session.ownNotes
            guard !transcript.isEmpty || audio != nil || !ownNotes.isEmpty else {
                lastError = "Nothing was recorded."
                return
            }
            // File the note first, so a crash during the notes pass loses nothing.
            // A transcript below the word minimum gets its final body at once: a
            // small model invents notes to fill the sections, so the model does not run.
            let hasModel = CleanupModel.General.isInstalled
            let tooShort = !transcript.isEmpty && !MeetingNotesGenerator.hasEnoughSpeech(transcript)
            var note = Note(
                id: noteID, title: title,
                body: tooShort
                    ? MeetingNotesGenerator.shortTranscriptBody(ownNotes: ownNotes, hasAudio: audio != nil)
                    : Self.placeholderBody(hasModel: hasModel, transcriptEmpty: transcript.isEmpty, ownNotes: ownNotes),
                transcript: transcript.isEmpty ? nil : transcript,
                audio: audio)
            Self.notesStore(for: ownerID, live: store).upsertNote(note)

            if hasModel, !transcript.isEmpty, !tooShort {
                await MlxCleanupService.prepareGeneralIfInstalled()
                // Every outcome replaces "Writing notes...", which must not stay forever.
                // The warning goes on all three: it is most of the reason for an empty result.
                let warning = MeetingNotesGenerator.lowConfidenceWarning(meanConfidence: session.meanConfidence)
                switch await MeetingNotesGenerator.live.finalNotes(transcript: transcript, ownNotes: ownNotes) {
                case .notes(let notes):
                    note.body = MeetingNotesGenerator.finalBody(notes: notes, warning: warning)
                case .nothingClear:
                    note.body = MeetingNotesGenerator.nothingClearBody(
                        ownNotes: ownNotes, warning: warning, hasAudio: audio != nil)
                case .failed:
                    note.body = MeetingNotesGenerator.notesFailedBody(
                        ownNotes: ownNotes, warning: warning, hasAudio: audio != nil)
                }
                note.updatedAt = Date()
                Self.notesStore(for: ownerID, live: store).upsertNote(note)
            }
            readyNoteTitle = title
            readyAt = Date()
        }
    }

    /// Where a finished meeting's note goes. Normally the live store. After a
    /// sign-out that store holds no account, and a note filed there would never
    /// load again, so write to the owner's own file. `activate(userID:)` loads it
    /// at the next sign-in. Chosen at each write, so a sign-in between the
    /// placeholder and the written notes moves the second write to the live store.
    static func notesStore(for ownerID: String?, live: NotesStore) -> NotesStore {
        guard let ownerID, live.currentUserID != ownerID else { return live }
        return NotesStore(fileURL: NotesStore.fileURL(forUserID: ownerID))
    }

    func showLiveWindow() {
        window.show()
    }

    /// Behind the sign-in gate. A meeting still recording keeps recording; the
    /// tray's Stop ends it.
    func hideLiveWindow() {
        window.hide()
    }

    // MARK: - Snapshot seeding

    /// Fixed states for the PNG renderer. Nothing is polled or recorded.
    func seedPromptForSnapshot(_ call: DetectedCall) {
        prompt = call
        promptAt = Date()
    }

    func seedReadyForSnapshot(title: String) {
        readyNoteTitle = title
        readyAt = Date()
    }

    func seedSessionForSnapshot(_ session: MeetingSession) {
        self.session = session
    }

    /// Lets a test call `stopNotes()`, which needs the state `start(state:)` would
    /// give it. That one also starts the poll, which a test must not do.
    func seedStateForTesting(_ state: AppState) {
        self.state = state
    }

    // MARK: - Copy

    nonisolated static func noteTitle(for call: DetectedCall, startedAt: Date) -> String {
        if let calendar = call.calendarTitle, !calendar.isEmpty { return calendar }
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, h:mm a"
        return "\(call.name) \(formatter.string(from: startedAt))"
    }

    nonisolated static func placeholderBody(hasModel: Bool, transcriptEmpty: Bool, ownNotes: String) -> String {
        let status: String
        if transcriptEmpty {
            status = "No speech was transcribed. The recording is saved."
        } else if hasModel {
            status = "Writing notes..."
        } else {
            status = "Transcript and recording saved. Install the assistant model in Settings to get meeting notes."
        }
        return MeetingNotesGenerator.appendingOwnNotes(status, ownNotes)
    }
}
