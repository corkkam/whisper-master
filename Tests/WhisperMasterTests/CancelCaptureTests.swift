@preconcurrency import AVFoundation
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

    // MARK: - The race

    /// Cancel a live recording, then press push-to-talk again at 0, 50, 200 and 500 ms, on a warm
    /// and a cold engine, and speak for 600 ms. The next dictation returns its words.
    func testTheNextDictationAfterACancelKeepsItsWords() async throws {
        var lost: [String] = []
        for engine in Engine.allCases {
            for delay: UInt64 in [0, 50, 200, 500] {
                let fake = SlowFakeTranscriber(cancelMs: 100, reloadMs: engine.reloadMs)
                let viewModel = viewModel(fake)
                try await viewModel.startEngine { _ in }
                viewModel.state.phase = .recording

                viewModel.cancelSession()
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
        XCTAssertEqual(lost, [], "the next dictation lost its words")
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
