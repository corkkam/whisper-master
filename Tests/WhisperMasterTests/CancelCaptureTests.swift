@preconcurrency import AVFoundation
import AppKit
import FluidAudio
import XCTest

@testable import WhisperMaster

/// A cancel, then the next press. `FluidAudioStreamingTranscriber.cancel()` clears `started`,
/// awaits the manager's cancel, and swaps in a fresh manager after a second await. A `start()`
/// that runs between the two awaits starts the old manager, and the swap then installs one that
/// never started: the next dictation streams into nothing and returns no words. The fake below
/// keeps that order, with sleeps where the real one awaits, so the race is reproduced without a
/// model or a microphone.
@MainActor
final class CancelCaptureTests: XCTestCase {
    /// How long the fake's two awaits take. A cold engine loads the models again in the second.
    private enum Engine: String, CaseIterable {
        case warm, cold
        var reloadMs: UInt64 { self == .warm ? 150 : 400 }
    }

    private static let words = "the next dictation"

    private func viewModel(_ transcriber: SlowFakeTranscriber) -> DictationViewModel {
        DictationViewModel(
            state: AppState(), microphoneCapture: MicrophoneCaptureService(),
            permissionsManager: PermissionsManager(), transcriber: transcriber,
            textInjector: TextInjector())
    }

    private static func buffer() -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600)!
        buffer.frameLength = 1_600
        return buffer
    }

    /// What the stream gave so far, as one confirmed window.
    private static func heard(_ words: String) -> StreamingTranscriptUpdate {
        StreamingTranscriptUpdate(
            partialText: "", confirmedText: words, latestText: words, isConfirmed: true, confidence: 1)
    }

    /// A live recording that already heard `words`.
    private func recording(_ words: String? = nil, _ transcriber: SlowFakeTranscriber = SlowFakeTranscriber())
        -> DictationViewModel {
        let viewModel = viewModel(transcriber)
        viewModel.state.phase = .recording
        if let words { viewModel.applyTranscriptUpdate(Self.heard(words)) }
        return viewModel
    }

    /// Runs `body` with the clipboard saved and put back, so a test leaves the developer's alone.
    private func keepingTheClipboard(_ body: () async throws -> Void) async rethrows {
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let saved { pasteboard.setString(saved, forType: .string) }
        }
        try await body()
    }

    override func tearDown() {
        AppClock.pinned = nil
        super.tearDown()
    }

    /// Runs `body` with the persisted hold-to-talk setting saved and put back.
    private func keepingHoldToTalk(_ body: () -> Void) {
        let key = AppState.holdToTalkDefaultsKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        body()
    }

    // MARK: - The race

    private enum Cancel { case session, bar }

    /// Cancel a live recording, then press push-to-talk again at 0, 50, 200 and 500 ms, on a warm
    /// and a cold engine, and speak for 600 ms. Returns the cases whose next dictation lost its words.
    private func lostCases(_ cancel: Cancel) async throws -> [String] {
        var lost: [String] = []
        for engine in Engine.allCases {
            for delay: UInt64 in [0, 50, 200, 500] {
                let fake = SlowFakeTranscriber(cancelMs: 100, reloadMs: engine.reloadMs)
                let viewModel = viewModel(fake)
                try await viewModel.startEngine()
                viewModel.state.phase = .recording

                switch cancel {
                case .session: viewModel.cancelSession()
                case .bar: viewModel.cancelCapture(source: .bar)
                }
                try await Task.sleep(nanoseconds: delay * 1_000_000)
                try await viewModel.startEngine()
                // Speak: a buffer now, another after the longest cancel has ended.
                try? await fake.append(Self.buffer())
                try await Task.sleep(nanoseconds: 600_000_000)
                try? await fake.append(Self.buffer())
                let words = try? await fake.stop()
                if words != Self.words { lost.append("\(engine) engine, press at \(delay) ms") }
            }
        }
        return lost
    }

    func testTheNextDictationAfterACancelKeepsItsWords() async throws {
        let lost = try await lostCases(.session)
        XCTAssertEqual(lost, [], "the next dictation lost its words")
    }

    func testTheNextDictationAfterTheXKeepsItsWords() async throws {
        let lost = try await lostCases(.bar)
        XCTAssertEqual(lost, [], "the next dictation lost its words")
    }

    // MARK: - What the x clears

    private final class Counter { var resets = 0 }

    func testTheXClearsTheSessionBeforeItReturns() {
        let viewModel = recording()
        let counter = Counter()
        viewModel.hotkeyGestureReset = { counter.resets += 1 }
        viewModel.handleHotkeyHandsFree()
        viewModel.refuseForSignIn("Sign in to use the assistant")
        viewModel.state.audioLevel = 0.6
        viewModel.enqueueAudioBuffer(Self.buffer(), generation: viewModel.captureGeneration)
        XCTAssertFalse(viewModel.pendingAppendTasks.isEmpty)

        viewModel.cancelCapture(source: .bar)

        XCTAssertEqual(viewModel.state.phase, .idle, "the next press starts at once")
        XCTAssertTrue(viewModel.state.canStart)
        XCTAssertEqual(viewModel.captureGeneration, 1)
        XCTAssertFalse(viewModel.state.handsFreeActive)
        XCTAssertEqual(counter.resets, 1, "the latch must not outlive the session")
        XCTAssertFalse(viewModel.holdWordsForSignIn)
        XCTAssertFalse(viewModel.state.commandCaptureArmed)
        XCTAssertFalse(viewModel.state.agentCaptureArmed)
        XCTAssertTrue(viewModel.pendingAppendTasks.isEmpty)
        XCTAssertNil(viewModel.noteAudioWriter)
        XCTAssertNil(viewModel.recordingStartedAt)
        XCTAssertEqual(viewModel.state.audioLevel, 0)
        XCTAssertNotNil(viewModel.cancelTask, "the engine's cancel runs after the return")
    }

    func testTheXOnlyEndsALiveRecording() {
        for phase: RecordingPhase in [.idle, .preparingModels, .stopping, .failed("x")] {
            let viewModel = viewModel(SlowFakeTranscriber())
            viewModel.state.phase = phase
            viewModel.cancelCapture(source: .bar)
            XCTAssertEqual(viewModel.state.phase, phase)
            XCTAssertEqual(viewModel.captureGeneration, 0)
            XCTAssertNil(viewModel.cancelTask)
        }
    }

    /// A cancel writes no trace row, no history row, no note audio, and leaves the clipboard.
    func testTheXFilesNothingAndLeavesTheClipboard() {
        let viewModel = recording("send the draft to Priya")
        let state = viewModel.state
        let traces = (state.traces.dictation.count, state.traces.assistant.count)
        let history = state.history.count
        let clipboard = NSPasteboard.general.changeCount

        viewModel.cancelCapture(source: .bar)

        XCTAssertEqual(state.traces.dictation.count, traces.0)
        XCTAssertEqual(state.traces.assistant.count, traces.1)
        XCTAssertEqual(state.history.count, history)
        XCTAssertEqual(NSPasteboard.general.changeCount, clipboard)
        XCTAssertNil(state.undeliveredText)
        XCTAssertEqual(state.cancelledText, "send the draft to Priya")
    }

    // MARK: - The recovery

    /// With words, the band says Cancelled and offers Keep text for 6 s. The stream's copy goes at
    /// once, and the band's copy goes at 6 s.
    func testKeepTextHoldsSixSecondsThenTheWordsGo() {
        let t0 = Date()
        AppClock.pinned = t0
        let viewModel = recording("send the draft to Priya")
        let state = viewModel.state

        viewModel.cancelCapture(source: .bar)

        XCTAssertEqual(state.notchBand, .cancelled)
        XCTAssertTrue(state.notchWindowTakesClicks, "Keep text takes a click")
        XCTAssertEqual(viewModel.rawConfirmedTranscript, "")
        XCTAssertEqual(viewModel.rawVolatileTranscript, "")
        for t in stride(from: 0.5, through: 5.5, by: 0.5) {
            AppClock.pinned = t0.addingTimeInterval(t)
            state.holdTimedBanners()
        }
        XCTAssertEqual(state.notchBand, .cancelled)
        AppClock.pinned = t0.addingTimeInterval(AppState.cancelledWindow)
        state.holdTimedBanners()
        XCTAssertNil(state.cancelledText)
        XCTAssertNil(state.cancelledAt)
        XCTAssertNotEqual(state.notchBand, .cancelled)
    }

    /// With no words, a 1.1 s "Cancelled" beat that takes no click.
    func testTheXWithNoWordsShowsABriefCancelled() {
        let t0 = Date()
        AppClock.pinned = t0
        let viewModel = recording()
        let state = viewModel.state

        viewModel.cancelCapture(source: .bar)

        XCTAssertNil(state.cancelledText)
        XCTAssertEqual(state.notchBand, .commandConfirmation)
        XCTAssertEqual(state.commandConfirmation, "Cancelled")
        XCTAssertEqual(state.commandConfirmationDetail, "")
        XCTAssertEqual(state.commandConfirmationWindow, AppState.cancelledBeatDuration)
        XCTAssertEqual(state.commandConfirmationTarget, NotchTapTarget.none)
        XCTAssertFalse(state.notchWindowTakesClicks)
        AppClock.pinned = t0.addingTimeInterval(1.0)
        state.holdTimedBanners()
        XCTAssertEqual(state.notchBand, .commandConfirmation)
        AppClock.pinned = t0.addingTimeInterval(1.5)
        state.holdTimedBanners()
        XCTAssertNil(state.commandConfirmation)
    }

    /// Keep text sends the words where undelivered words go: the clipboard, and the undelivered
    /// band with its Copy.
    func testKeepTextMovesTheWordsToTheUndeliveredBand() async {
        await keepingTheClipboard {
            let words = "send the draft to Priya \(UUID())"
            let viewModel = recording(words)
            viewModel.cancelCapture(source: .bar)

            viewModel.keepCancelledText()

            XCTAssertNil(viewModel.state.cancelledText)
            XCTAssertNil(viewModel.state.cancelledAt)
            XCTAssertEqual(viewModel.state.undeliveredText, words)
            XCTAssertEqual(viewModel.state.undeliveredTitle, "Kept on the clipboard")
            XCTAssertEqual(viewModel.state.notchBand, .undelivered)
            XCTAssertEqual(NSPasteboard.general.string(forType: .string), words)
        }
    }

    /// A new dictation takes the band back, and its start clears the words. `startRecording` needs
    /// the microphone and the engine, so the clear is read from the source.
    func testANewDictationClearsTheCancelledWords() throws {
        let viewModel = recording("send the draft to Priya")
        viewModel.cancelCapture(source: .bar)
        viewModel.state.phase = .recording
        XCTAssertFalse(viewModel.state.shouldShowCancelled)
        XCTAssertNotEqual(viewModel.state.notchBand, .cancelled)

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(
            contentsOf: root.appendingPathComponent("Sources/WhisperMaster/App/DictationViewModel.swift"),
            encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "func startRecording("))
        let end = try XCTUnwrap(text.range(of: "\n    func ", range: start.upperBound..<text.endIndex))
        let body = text[start.upperBound..<end.lowerBound]
        XCTAssertTrue(body.contains("state.cancelledText = nil"))
        XCTAssertTrue(body.contains("state.cancelledAt = nil"))
    }

    // MARK: - The generation

    /// A buffer the cancelled capture's tap delivered late is dropped. The next capture's buffer is
    /// kept, also while it starts: the guard is the generation, never the phase.
    func testABufferFromACancelledCaptureIsDropped() async throws {
        let fake = SlowFakeTranscriber(cancelMs: 10, reloadMs: 10)
        let viewModel = viewModel(fake)
        try await viewModel.startEngine()
        viewModel.state.phase = .recording
        viewModel.cancelCapture(source: .bar)
        try await viewModel.startEngine()
        viewModel.state.phase = .preparingModels

        viewModel.enqueueAudioBuffer(Self.buffer(), generation: 0)
        XCTAssertTrue(viewModel.pendingAppendTasks.isEmpty, "the stale buffer never reached the engine")
        viewModel.enqueueAudioBuffer(Self.buffer(), generation: viewModel.captureGeneration)
        for _ in 0..<100 where !viewModel.pendingAppendTasks.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let appended = await fake.appended
        XCTAssertEqual(appended, 1)
    }

    // MARK: - A failed capture

    /// A capture that fails while it records keeps the words it heard, on the undelivered band.
    func testAFailedCaptureKeepsItsWordsOnTheUndeliveredBand() async {
        await keepingTheClipboard {
            let words = "send the draft to Priya \(UUID())"
            let viewModel = recording(words, SlowFakeTranscriber(cancelMs: 10, reloadMs: 10))

            await viewModel.handleFailure(FluidAudioStreamingTranscriber.TranscriberError.notStarted)

            XCTAssertEqual(viewModel.state.phase, .idle)
            XCTAssertNil(viewModel.state.failedAt)
            XCTAssertEqual(viewModel.state.undeliveredText, words)
            XCTAssertEqual(viewModel.state.undeliveredTitle, "Dictation failed")
            XCTAssertEqual(viewModel.state.notchBand, .undelivered)
            XCTAssertEqual(NSPasteboard.general.string(forType: .string), words)
        }
    }

    func testAFailedCaptureWithNoWordsStillFails() async {
        let viewModel = recording(nil, SlowFakeTranscriber(cancelMs: 10, reloadMs: 10))
        await viewModel.handleFailure(FluidAudioStreamingTranscriber.TranscriberError.notStarted)
        XCTAssertNotEqual(viewModel.state.phase, .idle)
        XCTAssertNil(viewModel.state.undeliveredText)
    }

    // MARK: - When the x shows

    /// The x shows on a live recording that no held key keeps open: hands-free and toggle, not a hold.
    func testTheXShowsOnlyWhenNoHeldKeyKeepsTheBarOpen() {
        keepingHoldToTalk {
            let state = AppState()
            state.phase = .recording
            state.holdToTalkEnabled = true
            XCTAssertFalse(state.showsCaptureControls, "a held key")
            XCTAssertFalse(state.notchWindowTakesClicks)
            state.handsFreeActive = true
            XCTAssertTrue(state.showsCaptureControls, "hands-free")
            XCTAssertTrue(state.notchWindowTakesClicks, "the x takes a click")
            state.handsFreeActive = false
            state.holdToTalkEnabled = false
            XCTAssertTrue(state.showsCaptureControls, "toggle")
            for phase: RecordingPhase in [.idle, .preparingModels, .stopping, .failed("x")] {
                state.phase = phase
                XCTAssertFalse(state.showsCaptureControls, "\(phase)")
            }
        }
    }

    // MARK: - Review of PR #130

    /// Finding 4. The chord or the agent key that started a capture holds it open, in toggle mode
    /// too, so the x does not show. A chord that only re-labelled a toggle capture does not hold
    /// it: its release does not end it, so the x stays.
    func testAHeldChordOrAgentKeyHidesTheX() {
        keepingHoldToTalk {
            let viewModel = recording()
            let state = viewModel.state
            state.holdToTalkEnabled = false
            state.commandCaptureArmed = true
            XCTAssertTrue(state.showsCaptureControls, "the chord re-labelled a toggle capture")
            viewModel.commandChordOwnsSession = true
            XCTAssertFalse(state.showsCaptureControls, "the chord started it and holds it open")
            XCTAssertFalse(state.notchWindowTakesClicks)
            viewModel.commandChordOwnsSession = false
            viewModel.agentKeyOwnsSession = true
            XCTAssertFalse(state.showsCaptureControls, "the agent key started it and holds it open")
            viewModel.cancelCapture(source: .bar)
            state.phase = .recording
            XCTAssertTrue(state.showsCaptureControls, "the end of the capture let go of the key")
        }
    }

    /// Finding 1. The no-words beat is a confirmation with no tap target. The next dictation hides
    /// it, and the hold rule keeps a hidden confirmation's clock for up to 30 s, so it would show
    /// after that dictation's paste. The start of a dictation clears it. `startRecording` needs the
    /// microphone, so the clear is read from the source, and the hold is driven.
    func testANewDictationClearsAHeldCancelledBeat() throws {
        let t0 = Date()
        AppClock.pinned = t0
        let viewModel = recording()
        viewModel.cancelCapture(source: .bar)
        let state = viewModel.state
        XCTAssertEqual(state.commandConfirmationTarget, NotchTapTarget.none)
        state.phase = .recording
        for t in stride(from: 0.5, through: 10, by: 0.5) {
            AppClock.pinned = t0.addingTimeInterval(t)
            state.holdTimedBanners()
        }
        state.phase = .idle
        XCTAssertEqual(state.notchBand, .commandConfirmation, "held, the beat outlives the next dictation")

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(
            contentsOf: root.appendingPathComponent("Sources/WhisperMaster/App/DictationViewModel.swift"),
            encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "func startRecording("))
        let end = try XCTUnwrap(text.range(of: "\n    func ", range: start.upperBound..<text.endIndex))
        let body = text[start.upperBound..<end.lowerBound]
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(
            body.contains("if state.commandConfirmationTarget == .none { state.commandConfirmation = nil"),
            "the start of a dictation clears a news-only confirmation")
    }

    /// Finding 2. The cancelled stream can still deliver an update after the cancel, and the next
    /// capture's stream delivers its own. Only the current capture's words are kept.
    func testAnUpdateFromACancelledCaptureIsDropped() async throws {
        let fake = SlowFakeTranscriber(cancelMs: 10, reloadMs: 10)
        let viewModel = viewModel(fake)
        try await viewModel.startEngine()
        viewModel.state.phase = .recording
        viewModel.cancelCapture(source: .bar)
        try await viewModel.startEngine()
        viewModel.state.phase = .recording

        let handlers = await fake.handlers
        XCTAssertEqual(handlers.count, 2)
        handlers[0](Self.heard("words from the cancelled capture"))
        handlers[1](Self.heard("the next dictation"))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(viewModel.rawConfirmedTranscript, "the next dictation")
    }

    /// Finding 3. A cancel and a failure end the session before they await the engine, so the x
    /// pressed in that time finds nothing live: no Cancelled band, no second teardown.
    func testTheXRefusesWhileASessionEnds() async {
        let cancelled = recording("send the draft to Priya")
        cancelled.cancelSession()
        XCTAssertEqual(cancelled.state.phase, .idle, "the cancel ended the session before its await")
        XCTAssertFalse(cancelled.state.showsCaptureControls)
        cancelled.cancelCapture(source: .bar)
        XCTAssertNil(cancelled.state.cancelledText, "the x did nothing")

        await keepingTheClipboard {
            let words = "send the draft to Priya \(UUID())"
            let failed = recording(words, SlowFakeTranscriber(cancelMs: 200, reloadMs: 10))
            let failure = Task { await failed.handleFailure(FluidAudioStreamingTranscriber.TranscriberError.notStarted) }
            for _ in 0..<10 { await Task.yield() }
            XCTAssertNotEqual(failed.state.phase, .recording, "the failure ended the session before its await")
            failed.cancelCapture(source: .bar)
            await failure.value
            XCTAssertNil(failed.state.cancelledText, "the x did nothing")
            XCTAssertEqual(failed.state.undeliveredText, words)
            XCTAssertEqual(failed.state.undeliveredTitle, "Dictation failed")
        }
    }
}

/// Keeps the order of `FluidAudioStreamingTranscriber`: `cancel()` clears `started`, awaits the
/// manager's cancel, then swaps in a fresh manager after a second await. A start between the two
/// awaits starts the old manager, and the swap leaves one that never started.
actor SlowFakeTranscriber: LocalStreamingTranscriber {
    private final class Manager {
        var streaming = false
        var frames = 0
    }

    private var manager = Manager()
    private var started = false
    private let cancelNanoseconds: UInt64
    private let reloadNanoseconds: UInt64
    /// Every buffer that reached `append` while started.
    private(set) var appended = 0
    /// The update handler of each `start`, oldest first. A test calls an old one to play an
    /// update that the cancelled stream delivers late.
    private(set) var handlers: [@Sendable (StreamingTranscriptUpdate) -> Void] = []

    init(cancelMs: UInt64 = 100, reloadMs: UInt64 = 150) {
        cancelNanoseconds = cancelMs * 1_000_000
        reloadNanoseconds = reloadMs * 1_000_000
    }

    func prepareModels(progress: @escaping @Sendable (DownloadProgress) -> Void) async throws {}

    func start(updateHandler: @escaping @Sendable (StreamingTranscriptUpdate) -> Void) async throws {
        handlers.append(updateHandler)
        started = true
        manager.streaming = true
    }

    func append(_ buffer: AVAudioPCMBuffer) async throws {
        guard started else { throw FluidAudioStreamingTranscriber.TranscriberError.notStarted }
        appended += 1
        if manager.streaming { manager.frames += Int(buffer.frameLength) }
    }

    func stop() async throws -> String {
        guard started else { throw FluidAudioStreamingTranscriber.TranscriberError.notStarted }
        started = false
        let heard = manager.frames > 0
        manager = Manager()
        return heard ? "the next dictation" : ""
    }

    func cancel() async {
        started = false
        let old = manager
        // `await manager.cancel()`
        try? await Task.sleep(nanoseconds: cancelNanoseconds)
        old.streaming = false
        // `manager = try? await freshManager(config:)`
        try? await Task.sleep(nanoseconds: reloadNanoseconds)
        manager = Manager()
    }
}
