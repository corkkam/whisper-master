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
                try await viewModel.startEngine { _ in }
                viewModel.state.phase = .recording

                switch cancel {
                case .session: viewModel.cancelSession()
                case .bar: viewModel.cancelCapture(source: .bar)
                }
                try await Task.sleep(nanoseconds: delay * 1_000_000)
                try await viewModel.startEngine { _ in }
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
        try await viewModel.startEngine { _ in }
        viewModel.state.phase = .recording
        viewModel.cancelCapture(source: .bar)
        try await viewModel.startEngine { _ in }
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
        let key = AppState.holdToTalkDefaultsKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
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

    init(cancelMs: UInt64 = 100, reloadMs: UInt64 = 150) {
        cancelNanoseconds = cancelMs * 1_000_000
        reloadNanoseconds = reloadMs * 1_000_000
    }

    func prepareModels(progress: @escaping @Sendable (DownloadProgress) -> Void) async throws {}

    func start(updateHandler: @escaping @Sendable (StreamingTranscriptUpdate) -> Void) async throws {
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
