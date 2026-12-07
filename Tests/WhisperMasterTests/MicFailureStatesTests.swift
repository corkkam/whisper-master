import AVFoundation
import XCTest

@testable import WhisperMaster

/// The named microphone failures: access off, no sound, heard nothing. The start Task
/// itself needs an engine and a microphone, so what it does with a denied permission is
/// tested through `handleFailure`, the one place it ends.
@MainActor
final class MicFailureStatesTests: XCTestCase {
    private func firing(_ name: String = "MacBook Pro Microphone") -> (SilenceWatch, String) {
        var watch = SilenceWatch()
        watch.observe(level: 0, at: 0)
        watch.observe(level: 0, at: 2)
        return (watch, name)
    }

    // MARK: Access off

    func testADeniedPermissionIsAnIdleBandNotAFailure() async {
        let viewModel = DictationViewModel()
        viewModel.state.phase = .preparingModels
        await viewModel.handleFailure(MicrophoneCaptureService.CaptureError.permissionDenied)

        let state = viewModel.state
        XCTAssertEqual(state.phase, .idle, "no red Failed line")
        XCTAssertNil(state.failedAt)
        XCTAssertEqual(state.commandConfirmation, "Microphone access is off")
        XCTAssertEqual(state.commandConfirmationDetail, "Tap to open Settings")
        XCTAssertEqual(state.commandConfirmationTarget, .microphoneSettings)
        XCTAssertEqual(state.commandConfirmationWindow, AppState.failedBannerDuration)
        XCTAssertTrue(state.shouldShowCommandConfirmation)
    }

    func testAnyOtherCaptureFailureIsStillAFailure() async {
        let viewModel = DictationViewModel()
        viewModel.state.phase = .preparingModels
        await viewModel.handleFailure(MicrophoneCaptureService.CaptureError.engineStartFailed)
        XCTAssertEqual(viewModel.state.phase, .failed("Couldn't start the microphone."))
        XCTAssertNil(viewModel.state.commandConfirmation)
    }

    func testTheRouteNotSettledErrorKeepsItsText() {
        XCTAssertEqual(
            MicrophoneCaptureService.CaptureError.microphoneUnavailable.errorDescription,
            "The microphone isn't available right now.")
    }

    // MARK: The end of an empty session

    func testASilentMicrophoneEndsWithANoSoundBandThatOpensSoundSettings() {
        let viewModel = DictationViewModel()
        viewModel.state.phase = .idle
        let (watch, name) = firing()
        viewModel.showEmptyEndNotice(silence: watch, inputName: name, sessionDuration: 3)

        let state = viewModel.state
        XCTAssertEqual(state.commandConfirmation, "No sound from MacBook Pro Micro\u{2026}")
        XCTAssertEqual(state.commandConfirmationDetail, "Tap to open Sound settings")
        XCTAssertEqual(state.commandConfirmationTarget, .soundSettings)
        XCTAssertEqual(state.commandConfirmationWindow, AppState.failedBannerDuration)
    }

    func testHeardNothingIsOneLineForTwoSecondsAndTakesNoTap() {
        let viewModel = DictationViewModel()
        viewModel.state.phase = .idle
        var watch = SilenceWatch()
        watch.observe(level: 0.2, at: 0)
        viewModel.showEmptyEndNotice(silence: watch, inputName: nil, sessionDuration: 2)

        let state = viewModel.state
        XCTAssertEqual(state.commandConfirmation, "Heard nothing")
        XCTAssertEqual(state.commandConfirmationDetail, "", "never the Saved to Notes default")
        XCTAssertEqual(state.commandConfirmationTarget, .none)
        XCTAssertEqual(state.commandConfirmationWindow, 2)
    }

    func testAShortSessionOrAnUnmeasuredOneShowsNothing() {
        let viewModel = DictationViewModel()
        viewModel.state.phase = .idle
        var heard = SilenceWatch()
        heard.observe(level: 0.2, at: 0)
        viewModel.showEmptyEndNotice(silence: heard, inputName: nil, sessionDuration: 1)
        viewModel.showEmptyEndNotice(silence: SilenceWatch(), inputName: nil, sessionDuration: 30)
        XCTAssertNil(viewModel.state.commandConfirmation)
    }

    func testACancelClearsTheSilentLabel() {
        let viewModel = DictationViewModel()
        viewModel.state.phase = .recording
        viewModel.state.silentInputName = "MacBook Pro Microphone"
        viewModel.cancelSession()
        XCTAssertNil(viewModel.state.silentInputName)
    }

    // MARK: The label

    func testTheListeningLabelNamesTheDeviceWhileTheWatchFires() {
        let line = NotchActivity.listening.label(holdToTalk: true, silentInput: "AirPods Pro")
        XCTAssertEqual(line, "No sound from AirPods Pro")
        XCTAssertEqual(NotchActivity.listening.label(holdToTalk: true), "Dictating")
    }

    func testTheSilentLabelOutranksADestinationAndLeavesOtherStatesAlone() {
        XCTAssertEqual(
            NotchActivity.listening.label(holdToTalk: true, agentTarget: "repo", silentInput: "Mic"),
            "No sound from Mic")
        XCTAssertEqual(
            NotchActivity.transcribing.label(holdToTalk: true, silentInput: "Mic"), "Transcribing")
    }

    // MARK: The level

    private func buffer(_ channels: [[Float]]) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: AVAudioChannelCount(channels.count),
            interleaved: false)!
        let frames = channels.first?.count ?? 0
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(frames, 1)))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for (index, samples) in channels.enumerated() {
            for (frame, sample) in samples.enumerated() { buffer.floatChannelData![index][frame] = sample }
        }
        return buffer
    }

    func testTheLevelIsTheLoudestChannel() {
        let level = MicrophoneCaptureService.measuredLevel(of: buffer([[0, 0, 0, 0], [0.5, -0.5, 0.5, -0.5]]))
        XCTAssertEqual(level ?? -1, 0.5, accuracy: 0.0001, "a silent first channel does not hide the second")
    }

    func testASilentBufferIsMeasuredAsZeroNotAsUnmeasured() {
        XCTAssertEqual(MicrophoneCaptureService.measuredLevel(of: buffer([[0, 0], [0, 0]])), 0)
    }

    func testABufferWithNoFramesWasNotMeasured() {
        XCTAssertNil(MicrophoneCaptureService.measuredLevel(of: buffer([[], []])))
    }
}
