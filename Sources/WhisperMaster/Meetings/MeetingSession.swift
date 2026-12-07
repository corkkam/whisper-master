@preconcurrency import AVFoundation
import Foundation
import Observation

/// One audio source of a meeting: its buffers go, in order, through a resampler
/// into the recording and into a transcriber of its own.
///
/// **Its own transcriber, not the dictation one.** Push-to-talk keeps working
/// during a meeting, and `FluidAudioStreamingTranscriber` holds one session at a
/// time. Each stream loads Parakeet from disk once; it never downloads (the
/// session checks `TranscriberEngine.isInstalled` first).
///
/// Buffers go through an `AsyncStream` with **one** consumer, not a `Task` per
/// buffer: per-buffer tasks are not ordered, and out-of-order audio is garbage to
/// both the encoder and the recognizer.
final class MeetingAudioStream: @unchecked Sendable {
    let speaker: MeetingSpeaker
    private let transcriber = FluidAudioStreamingTranscriber()
    private let buffers: AsyncStream<AVAudioPCMBuffer>
    private let continuation: AsyncStream<AVAudioPCMBuffer>.Continuation
    private var consumer: Task<Void, Never>?

    /// A window with fewer words than this says nothing about the audio. The silent
    /// tail of a stream decodes to a word or two and scores 1.0.
    static let confidenceMinimumWords = 3

    /// Written by the update handler and the buffer consumer, read by `finish`.
    private struct Tally {
        /// The text of every window so far, in order, confirmed or not.
        var live = ""
        var buffers = 0
        /// Frames after the resampler (16 kHz mono).
        var frames = 0
        var peak: Float = 0
        /// Confidence times words, and the words, over windows of enough words.
        var confidenceSum = 0.0
        var confidenceWords = 0
    }
    private let lock = NSLock()
    private var tally = Tally()

    init(speaker: MeetingSpeaker) {
        self.speaker = speaker
        (buffers, continuation) = AsyncStream.makeStream(of: AVAudioPCMBuffer.self)
    }

    /// `onConfirmed` gets the whole live text so far on every window. The name is
    /// older than the behavior: it is the text of every window, not only the windows
    /// the engine confirmed.
    ///
    /// **Why not `confirmedText`.** The engine confirms a window only at confidence
    /// 0.80 with 10 s of context, and the text of a window it does not confirm is in
    /// neither of its tracks until `finish()`. A call heard at 0.34 to 0.87 showed no
    /// live text at all. The windows do not overlap, so their text joined in order is
    /// the transcript, and `MeetingTranscript.ingest(final:)` settles the small
    /// differences at stop. Dictation does not read this: it keeps `confirmedText`.
    func start(recorder: MeetingAudioRecorder,
               onConfirmed: @escaping @Sendable (String) -> Void) async throws {
        try await transcriber.prepareModels(progress: { _ in })
        try await transcriber.start { [weak self] update in
            guard let live = self?.record(update) else { return }
            onConfirmed(live)
        }
        let speaker = speaker
        let transcriber = transcriber
        let buffers = buffers
        consumer = Task.detached(priority: .userInitiated) { [weak self] in
            let resampler = MonoResampler()
            for await buffer in buffers {
                let mono = resampler.convert(buffer)
                self?.count(mono)
                guard let mono else { continue }
                recorder.append(mono, speaker: speaker)
                try? await transcriber.append(mono)
            }
        }
    }

    /// Called from the capture thread. Never blocks.
    func feed(_ buffer: AVAudioPCMBuffer) {
        continuation.yield(buffer)
    }

    /// Drain what is queued, then return the engine's final transcript.
    func finish() async -> String {
        continuation.finish()
        await consumer?.value
        // No audio came: there is nothing to finish, and the engine would only
        // complain about it.
        guard lock.withLock({ tally.buffers }) > 0 else {
            await cancel()
            logTotals(finalCharacters: 0)
            return ""
        }
        let text: String
        do {
            text = try await transcriber.stop()
        } catch {
            Log.meetings.error("\(self.speaker.rawValue, privacy: .public) final transcript failed: \(error.localizedDescription, privacy: .public)")
            text = ""
        }
        logTotals(finalCharacters: text.count)
        return text
    }

    func cancel() async {
        continuation.finish()
        consumer?.cancel()
        await transcriber.cancel()
    }

    /// The window confidence seen so far, as a sum of confidence times words and the
    /// words. Two streams add up to one mean.
    var confidence: (sum: Double, words: Int) {
        lock.withLock { (tally.confidenceSum, tally.confidenceWords) }
    }

    /// Add one window to the live text. Returns the whole live text, or nil when the
    /// window had no words.
    func record(_ update: StreamingTranscriptUpdate) -> String? {
        let words = update.latestText.split(whereSeparator: \.isWhitespace).count
        Log.meetings.debug("""
            \(self.speaker.rawValue, privacy: .public) window: confirmed \(update.isConfirmed, privacy: .public), \
            \(words) words, confidence \(update.confidence, format: .fixed(precision: 2))
            """)
        guard words > 0 else { return nil }
        return lock.withLock {
            tally.live += tally.live.isEmpty ? update.latestText : " " + update.latestText
            if words >= Self.confidenceMinimumWords {
                tally.confidenceSum += Double(update.confidence) * Double(words)
                tally.confidenceWords += words
            }
            return tally.live
        }
    }

    /// Count one buffer as it comes out of the resampler (nil when it could not be
    /// converted). The peak says whether the source ever carried a sound.
    private func count(_ mono: AVAudioPCMBuffer?) {
        var peak: Float = 0
        var frames = 0
        if let mono, let samples = mono.floatChannelData?[0] {
            frames = Int(mono.frameLength)
            for i in 0..<frames { peak = max(peak, abs(samples[i])) }
        }
        lock.withLock {
            tally.buffers += 1
            tally.frames += frames
            tally.peak = max(tally.peak, peak)
        }
    }

    /// What this stream saw, once, when it ends. Numbers only: no transcript text.
    private func logTotals(finalCharacters: Int) {
        let t = lock.withLock { tally }
        Log.meetings.notice("""
            \(self.speaker.rawValue, privacy: .public) stream ended: \(t.buffers) buffers, \(t.frames) frames, \
            peak \(t.peak, format: .fixed(precision: 4)), any sound \(t.peak > 0, privacy: .public), \
            final text \(finalCharacters) characters
            """)
    }
}

/// Whether the call audio has carried anything but digital silence. Fed from the
/// tap's IO queue, so the flags sit behind a lock.
final class SoundGate: @unchecked Sendable {
    private let lock = NSLock()
    private var heard = false
    private var sawBuffer = false

    /// True once, for the first buffer of any kind.
    func firstBuffer() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !sawBuffer else { return false }
        sawBuffer = true
        return true
    }

    /// True once, for the first buffer with a non-zero sample.
    func firstSound(in buffer: AVAudioPCMBuffer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !heard, Self.hasSound(buffer) else { return false }
        heard = true
        return true
    }

    static func hasSound(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard let data = buffer.floatChannelData else { return false }
        let channels = Int(buffer.format.channelCount)
        // Interleaved float keeps every channel in `data[0]`.
        let (planes, count) = buffer.format.isInterleaved
            ? (1, Int(buffer.frameLength) * channels) : (channels, Int(buffer.frameLength))
        for plane in 0..<planes {
            for i in 0..<count where data[plane][i] != 0 { return true }
        }
        return false
    }
}

/// A meeting being recorded: the mic as "You", the call app as "Others".
///
/// Owned by `MeetingController`; the live window observes it.
///
/// **`start` returns once the mic is up.** The call side (its transcriber and the
/// tap) runs in a task the session owns, because Core Audio holds the start of a tap
/// until the call app plays sound. On a Slack huddle that was 117 s, and everything
/// that waited for it (the live notes, the header, the hint) waited too.
@MainActor
@Observable
final class MeetingSession {
    enum StartError: LocalizedError {
        case microphoneDenied
        case engineNotInstalled

        var errorDescription: String? {
            switch self {
            case .microphoneDenied: return "Allow microphone access to take meeting notes."
            case .engineNotInstalled: return "The voice engine is still installing. Try again when it is ready."
            }
        }
    }

    /// Where the call side stands. The live header reads it.
    enum CallAudioState: Equatable, Sendable {
        /// No call audio: macOS before 14.2, or the tap failed. Only the mic records.
        case unavailable
        /// The call side is loading its model or setting up the tap.
        case starting
        /// The tap is set up and has delivered only exact silence. Core Audio holds a
        /// tap until the call app plays, so this can last minutes.
        case waitingForSound
        /// The tap has delivered a non-zero sample.
        case hearing
    }

    let call: DetectedCall
    let startedAt: Date
    private(set) var transcript = MeetingTranscript()
    /// Bullets the notes model wrote during the meeting, oldest first.
    private(set) var liveNotes: [String] = []
    /// What the user types in the live window. Kept verbatim in the final note.
    var ownNotes: String = ""
    /// Where the call side stands. Starts as `.starting`, and `start` makes it
    /// `.unavailable` on a macOS without process taps.
    private(set) var callAudio: CallAudioState = .starting
    /// True once the tap has started and is delivering. False while it is still
    /// starting, and when the call audio could not be captured (no consent, macOS
    /// older than 14.2). The meeting still records the mic.
    private(set) var capturesCallAudio = false
    private(set) var micLost = false
    /// True when no call app could be singled out, so the tap records every sound
    /// this Mac plays (music, a video) and not only the call.
    private(set) var tapsAllSound = false
    /// True once the tap has delivered a non-zero sample, so exact silence can be told
    /// from a call that is simply quiet.
    var heardCallAudio: Bool { callAudio == .hearing }
    /// The mean confidence the engine gave the windows of this meeting, 0 to 1, across
    /// both streams and weighted by words. Windows of fewer than
    /// `MeetingAudioStream.confidenceMinimumWords` do not count. Set by `stop`, and
    /// nil before it and when no window had enough words.
    private(set) var meanConfidence: Float?
    private var tapStartedAt: Date?
    /// Set when a poll finds the app the tap listens to playing sound. With the tap
    /// still silent, that is the one case where the permission is the likely cause.
    private var tappedAppPlaying = false

    /// How long the tap may deliver only exact silence before the header says so.
    static let silentCallHintAfter: TimeInterval = 20
    /// How often the app the tap listens to is checked for playing sound.
    static let playbackPollInterval: TimeInterval = 5

    private let recorder = MeetingAudioRecorder()
    private let mic = MicrophoneCaptureService()
    private let micStream = MeetingAudioStream(speaker: .me)
    private let callStream = MeetingAudioStream(speaker: .others)
    private var tap: AnyObject?
    /// The call side: its transcriber, then the tap, then the playback poll.
    private var callSetupTask: Task<Void, Never>?
    private var liveNotesTask: Task<Void, Never>?
    private var liveNotesCursorMs = 0
    /// Set by `stop`, `cancel` and `discardForTermination`. `start` and the call side
    /// check it after every suspension: Stop is on screen as soon as the session
    /// exists, and the two model loads alone take seconds, so a stop can land mid-start.
    /// Without the check, they went on to open the mic and the tap after `stop` had
    /// already torn everything down, and nothing ever released them.
    private var isStopped = false

    /// How often the running notes are refreshed.
    static let liveNotesInterval: TimeInterval = 180

    /// `glossary` is read once here: a term added during the meeting applies from the next one.
    init(call: DetectedCall, glossary: [String] = [], now: Date = Date()) {
        self.call = call
        self.startedAt = now
        transcript.glossary = glossary
    }

    /// Shown in the live header when the tap has run a while, heard nothing but
    /// digital silence, and the app it listens to is playing. It does not claim the
    /// permission is denied: it asks for a look.
    func callAudioHint(now: Date) -> String? {
        guard capturesCallAudio, let tapStartedAt,
              Self.permissionHintDue(state: callAudio, tappedAppPlaying: tappedAppPlaying,
                                     silentFor: now.timeIntervalSince(tapStartedAt))
        else { return nil }
        return "Not hearing the call yet. Allow audio in System Settings > Privacy & Security > Screen & System Audio Recording."
    }

    /// A silent call alone proves nothing: a quiet call is silent, and so is a call
    /// app that has not played yet. A silent tap while its app plays does.
    static func permissionHintDue(state: CallAudioState, tappedAppPlaying: Bool,
                                  silentFor: TimeInterval) -> Bool {
        state == .waitingForSound && tappedAppPlaying && silentFor >= silentCallHintAfter
    }

    /// Whether the app a tap listens to is playing, given the bundle id of every
    /// process that plays. A tap on one call app hears that app only, so only that
    /// app (by prefix: Chrome and Zoom play from helpers) counts. A tap on all sound
    /// hears every app but ours.
    static func tappedAppPlays(in playing: [String], family: String, global: Bool,
                               own: String?) -> Bool {
        if global || family.isEmpty {
            return playing.contains { id in own.map { !id.hasPrefix($0) } ?? true }
        }
        return playing.contains { $0.hasPrefix(family) }
    }

    /// Set when the audio starts, so transcript timestamps count from the audio and not
    /// from the seconds the model loads took.
    private var captureStartedAt: Date?

    var elapsedMs: Int { Int(Date().timeIntervalSince(captureStartedAt ?? startedAt) * 1000) }

    /// Returns once the mic is recording. The call side may still be starting.
    func start() async throws {
        guard await mic.ensurePermission() else { throw StartError.microphoneDenied }
        guard TranscriberEngine.slidingWindow.isInstalled else { throw StartError.engineNotInstalled }
        guard !isStopped else { return }

        try await micStream.start(recorder: recorder) { [weak self] text in
            Task { @MainActor in self?.ingest(text, from: .me) }
        }
        guard !isStopped else {
            await micStream.cancel()
            return
        }
        let micStream = micStream
        mic.onCaptureLost = { [weak self] in Task { @MainActor in self?.micLost = true } }
        recorder.markCaptureStart()
        captureStartedAt = Date()
        try mic.start(bufferHandler: { micStream.feed($0) }, levelHandler: { _ in })

        // Nothing below suspends, so a stop cannot land between the mic and these.
        // The notes first: they read the transcript, not the tap.
        startLiveNotes()
        startCallSide()
    }

    private func startCallSide() {
        guard #available(macOS 14.2, *) else {
            callAudio = .unavailable
            return
        }
        callSetupTask = Task { [weak self] in await self?.runCallSide() }
    }

    /// The app the tap listens to. A start by hand names no app, so it is the one on
    /// the mic, and only when there is none does the tap take all sound.
    private func tappedFamily() async -> String {
        if !call.bundleFamily.isEmpty { return call.bundleFamily }
        return await Task.detached {
            CallDetector.micHolderFamily(in: AudioOutputActivity.runningInputBundleIDs())
        }.value ?? ""
    }

    /// Load the call transcriber, set up the tap, and watch it. A stop can land at
    /// any suspension, so a check follows each one. After a stop, `stop` finishes or
    /// cancels the call stream and tears the tap down. This task only releases what
    /// it opened after that.
    @available(macOS 14.2, *)
    private func runCallSide() async {
        do {
            try await callStream.start(recorder: recorder) { [weak self] text in
                Task { @MainActor in self?.ingest(text, from: .others) }
            }
            guard !isStopped else {
                await callStream.cancel()
                return
            }
            let family = await tappedFamily()
            guard !isStopped else {
                await callStream.cancel()
                return
            }
            let tap = SystemAudioTap()
            self.tap = tap
            let callStream = callStream
            let gate = SoundGate()
            let began = startedAt
            // No suspension between `self.tap = tap` and the start call, so `stop`
            // sees the tap from the moment it exists.
            let global = try await tap.start(
                bundleFamily: family,
                onSetUp: { [weak self] global in
                    Task { @MainActor in self?.tapDidSetUp(global: global) }
                },
                handler: { [weak self] buffer in
                    callStream.feed(buffer)
                    if gate.firstBuffer() {
                        Log.meetings.notice("call tap: first buffer \(Date().timeIntervalSince(began), format: .fixed(precision: 1)) s after the meeting began")
                    }
                    if gate.firstSound(in: buffer) {
                        Log.meetings.notice("call tap: first non-zero sample \(Date().timeIntervalSince(began), format: .fixed(precision: 1)) s after the meeting began")
                        Task { @MainActor in self?.callAudioHeard() }
                    }
                })
            guard !isStopped else {
                // `stop` tore the tap down and owns the call stream. This only makes
                // sure the tap is gone.
                await tap.stop()
                return
            }
            tapsAllSound = global
            tapStartedAt = Date()
            capturesCallAudio = true
            // The set-up notice may still be queued behind this task.
            if callAudio == .starting { callAudio = .waitingForSound }
            Log.meetings.notice("call tap: start returned \(Date().timeIntervalSince(began), format: .fixed(precision: 1)) s after the meeting began")
            await watchForPlayback(family: family, global: global)
        } catch {
            // A stop ends a pending start with an error: that is not a failure.
            guard !isStopped else { return }
            Log.meetings.error("call audio unavailable: \(error.localizedDescription, privacy: .public)")
            callAudio = .unavailable
            tap = nil
            await callStream.cancel()
        }
    }

    /// The tap exists. Its start may still wait for the call app to play.
    private func tapDidSetUp(global: Bool) {
        guard !isStopped else { return }
        tapsAllSound = global
        if callAudio == .starting { callAudio = .waitingForSound }
    }

    private func callAudioHeard() {
        guard !isStopped, callAudio != .unavailable else { return }
        callAudio = .hearing
    }

    /// While the tap has heard nothing, look every few seconds whether the app it
    /// listens to is playing. The hint needs both. Each look is a Core Audio round
    /// trip, so it runs off the main actor.
    @available(macOS 14.2, *)
    private func watchForPlayback(family: String, global: Bool) async {
        let own = Bundle.main.bundleIdentifier
        while !isStopped, !Task.isCancelled, callAudio == .waitingForSound, !tappedAppPlaying {
            let playing = await Task.detached { AudioOutputActivity.runningOutputBundleIDs() }.value
            if Self.tappedAppPlays(in: playing, family: family, global: global, own: own) {
                tappedAppPlaying = true
                Log.meetings.notice("call tap: the app it listens to is playing, and the tap has heard only silence")
            }
            try? await Task.sleep(nanoseconds: UInt64(Self.playbackPollInterval * 1_000_000_000))
        }
    }

    /// Stop capture and return the finished transcript text. The recording is
    /// mixed into `<noteID>.m4a`. `meanConfidence` is set when this returns.
    func stop(noteID: UUID) async -> (transcript: String, audio: NoteAudio?) {
        isStopped = true
        liveNotesTask?.cancel()
        callSetupTask?.cancel()
        mic.stop()
        await stopTap()

        let at = elapsedMs
        // The call stream finishes whether its tap is running, pending or was never
        // made: with no audio it cancels and returns nothing.
        async let mine = micStream.finish()
        async let theirs = callStream.finish()
        let (micFinal, callFinal) = await (mine, theirs)
        // The final text is the whole transcript. Live updates that land after
        // `isStopped` are dropped, and it covers them.
        transcript.ingest(final: micFinal, from: .me, atMs: at)
        transcript.ingest(final: callFinal, from: .others, atMs: at)

        let micScore = micStream.confidence
        let callScore = callStream.confidence
        let words = micScore.words + callScore.words
        meanConfidence = words > 0 ? Float((micScore.sum + callScore.sum) / Double(words)) : nil

        let recorder = recorder
        let audio = await Task.detached { recorder.finish(noteID: noteID) }.value
        return (transcript.rendered(), audio)
    }

    /// Discard the meeting. A no-op once stopped: `stop` may still be mixing the
    /// recording, and deleting its tracks here would fail the mix.
    func cancel() async {
        guard !isStopped else { return }
        isStopped = true
        liveNotesTask?.cancel()
        callSetupTask?.cancel()
        mic.stop()
        await stopTap()
        await micStream.cancel()
        await callStream.cancel()
        recorder.cancel()
    }

    /// The app is quitting: no time to mix or transcribe, and nothing awaits.
    /// Deletes the tracks so both sides of the call do not outlive the app in the
    /// temporary folder. The private tap goes with the process.
    func discardForTermination() {
        isStopped = true
        liveNotesTask?.cancel()
        callSetupTask?.cancel()
        mic.stop()
        recorder.cancel()
    }

    /// Core Audio teardown is an IPC round trip, so it runs on the tap's own
    /// queue and this only waits for it. A tap still starting is not waited for:
    /// Core Audio may hold its start until the call app plays, and a stop must not
    /// wait for that. The tap ends itself when the start fails, and `runCallSide`
    /// makes sure of it.
    private func stopTap() async {
        let tap = self.tap
        self.tap = nil
        guard #available(macOS 14.2, *), let tap = tap as? SystemAudioTap else { return }
        if capturesCallAudio {
            await tap.stop()
        } else {
            Task.detached { await tap.stop() }
        }
    }

    /// Fill the transcript and notes for the PNG renderer. Nothing is captured.
    func seedForSnapshot(lines: [(MeetingSpeaker, Int, String)], liveNotes: [String], ownNotes: String,
                         capturesCallAudio: Bool = true) {
        var cumulative: [MeetingSpeaker: String] = [:]
        for (speaker, atMs, text) in lines {
            let joined = [cumulative[speaker], text].compactMap { $0 }.joined(separator: " ")
            cumulative[speaker] = joined
            transcript.ingest(confirmed: joined, from: speaker, atMs: atMs)
        }
        self.liveNotes = liveNotes
        self.ownNotes = ownNotes
        self.capturesCallAudio = capturesCallAudio
        callAudio = capturesCallAudio ? .hearing : .unavailable
    }

    /// The live text of one stream. After a stop it is dropped: the final text that
    /// `stop` takes holds every word of it.
    private func ingest(_ live: String, from speaker: MeetingSpeaker) {
        guard !isStopped else { return }
        transcript.ingest(confirmed: live, from: speaker, atMs: elapsedMs)
    }

    /// Every few minutes, turn what was said since the last pass into bullets.
    /// Only when the assistant model is already on disk; it is never downloaded
    /// for this.
    private func startLiveNotes() {
        liveNotesTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.liveNotesInterval * 1_000_000_000))
                // Gone means the meeting is over: leave, rather than wake every
                // three minutes for the life of the app.
                guard !Task.isCancelled, let self else { return }
                guard CleanupModel.General.isInstalled else { continue }
                let cursor = self.liveNotesCursorMs
                let recent = self.transcript.rendered(after: cursor)
                self.liveNotesCursorMs = self.elapsedMs
                guard !recent.isEmpty else { continue }
                await MlxCleanupService.prepareGeneralIfInstalled()
                if let bullets = await MeetingNotesGenerator.live.liveBullets(for: recent) {
                    self.liveNotes.append(bullets)
                }
            }
        }
    }
}

extension MeetingNotesGenerator {
    /// The shipped generator: the on-device general model.
    static let live = MeetingNotesGenerator { user, system, maxTokens in
        // A cut-off reduce would be returned as the finished notes, half a section and
        // all; nil hands `finalNotes` its own fallback (the map bullets) instead. A
        // cut-off map or live call keeps the bullets it finished.
        await MlxCleanupService.general.generateAgent(
            user, systemPrompt: system, maxTokens: maxTokens,
            discardIfCutOff: system == MeetingNotesGenerator.reduceSystem)
    }
}
