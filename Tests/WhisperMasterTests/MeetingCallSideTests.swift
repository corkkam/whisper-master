import XCTest

@testable import WhisperMaster

/// The live text of a stream, and the call side of a session: which windows reach the
/// transcript, how confidence is counted, and when the header may blame the permission.
final class MeetingAudioStreamTests: XCTestCase {
    private func update(_ text: String, confirmed: Bool = false, confidence: Float) -> StreamingTranscriptUpdate {
        StreamingTranscriptUpdate(
            partialText: "", confirmedText: "", latestText: text, isConfirmed: confirmed, confidence: confidence)
    }

    func testEveryWindowReachesTheLiveTextWhetherOrNotTheEngineConfirmedIt() {
        let stream = MeetingAudioStream(speaker: .others)
        // A window at 0.34 is not confirmed, and the engine keeps its text out of both tracks.
        XCTAssertEqual(stream.record(update("hello everyone", confidence: 0.34)), "hello everyone")
        XCTAssertEqual(stream.record(update("thanks for joining", confirmed: true, confidence: 0.9)),
                       "hello everyone thanks for joining")
        XCTAssertNil(stream.record(update("", confidence: 1)))
        XCTAssertEqual(stream.record(update("let us start", confidence: 0.6)),
                       "hello everyone thanks for joining let us start")
    }

    func testConfidenceIsWeightedByWordsAndSkipsWindowsOfFewWords() {
        let stream = MeetingAudioStream(speaker: .me)
        XCTAssertEqual(stream.confidence.words, 0)
        _ = stream.record(update("one two three four", confidence: 0.5))
        _ = stream.record(update("five six", confidence: 1.0))  // the silent tail scores 1.0
        _ = stream.record(update("a b c d e f", confidence: 0.8))
        let score = stream.confidence
        XCTAssertEqual(score.words, 10)
        XCTAssertEqual(score.sum / Double(score.words), (0.5 * 4 + 0.8 * 6) / 10, accuracy: 0.0001)
    }

    func testAStreamThatHeardNothingFinishesWithNothing() async {
        let stream = MeetingAudioStream(speaker: .others)
        let text = await stream.finish()
        XCTAssertEqual(text, "")
    }
}

@MainActor
final class MeetingCallSideTests: XCTestCase {
    func testThePermissionHintNeedsASilentTapAndAnAppThatPlays() {
        let due = { (state: MeetingSession.CallAudioState, playing: Bool, silent: TimeInterval) in
            MeetingSession.permissionHintDue(state: state, tappedAppPlaying: playing, silentFor: silent)
        }
        XCTAssertTrue(due(.waitingForSound, true, 20))
        XCTAssertFalse(due(.waitingForSound, false, 600), "a silent call alone proves nothing")
        XCTAssertFalse(due(.waitingForSound, true, 19))
        XCTAssertFalse(due(.hearing, true, 600))
        XCTAssertFalse(due(.starting, true, 600))
        XCTAssertFalse(due(.unavailable, true, 600))
    }

    func testATapOnOneAppCountsOnlyThatApp() {
        let slack = "com.tinyspeck.slackmacgap"
        XCTAssertFalse(MeetingSession.tappedAppPlays(
            in: ["com.spotify.client"], family: slack, global: false, own: "app.whispermaster.mac"))
        XCTAssertTrue(MeetingSession.tappedAppPlays(
            in: ["com.spotify.client", slack], family: slack, global: false, own: "app.whispermaster.mac"))
        // Chrome plays from a helper with its own suffix.
        XCTAssertTrue(MeetingSession.tappedAppPlays(
            in: ["com.google.Chrome.helper"], family: "com.google.Chrome", global: false, own: nil))
    }

    func testATapOnAllSoundCountsEveryAppButOurs() {
        XCTAssertTrue(MeetingSession.tappedAppPlays(
            in: ["com.spotify.client"], family: "", global: true, own: "app.whispermaster.mac"))
        XCTAssertTrue(MeetingSession.tappedAppPlays(in: [""], family: "", global: true, own: "app.whispermaster.mac"),
                      "a process with no bundle id is still another process")
        XCTAssertFalse(MeetingSession.tappedAppPlays(
            in: ["app.whispermaster.mac"], family: "", global: true, own: "app.whispermaster.mac"))
        XCTAssertFalse(MeetingSession.tappedAppPlays(in: [], family: "", global: true, own: nil))
    }

    func testTheHeaderSaysWhereTheCallSideStands() {
        XCTAssertEqual(MeetingLiveView.callAudioParts(.unavailable, tapsAllSound: false), ["mic only"])
        XCTAssertEqual(MeetingLiveView.callAudioParts(.starting, tapsAllSound: false), ["Starting call audio"])
        XCTAssertEqual(MeetingLiveView.callAudioParts(.waitingForSound, tapsAllSound: false),
                       ["Waiting for sound from the call"])
        XCTAssertEqual(MeetingLiveView.callAudioParts(.hearing, tapsAllSound: false), [])
        XCTAssertEqual(MeetingLiveView.callAudioParts(.hearing, tapsAllSound: true),
                       ["Recording all sound on this Mac"])
    }

    func testASeededSessionKeepsItsOldHeader() {
        let session = MeetingSession(call: DetectedCall(name: "Meeting", bundleFamily: "", calendarTitle: nil))
        defer { session.discardForTermination() }
        XCTAssertEqual(session.callAudio, .starting)
        XCTAssertNil(session.meanConfidence)
        session.seedForSnapshot(lines: [], liveNotes: [], ownNotes: "", capturesCallAudio: false)
        XCTAssertEqual(session.callAudio, .unavailable)
        session.seedForSnapshot(lines: [], liveNotes: [], ownNotes: "", capturesCallAudio: true)
        XCTAssertEqual(session.callAudio, .hearing)
        XCTAssertTrue(session.heardCallAudio)
    }
}
