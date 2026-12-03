import AVFoundation
import XCTest

@testable import WhisperMaster

/// Call detection is a debounced state machine over polled mic evidence. Pure and
/// clock-injected, so both debounces are pinned here rather than on a live call.
final class CallDetectorTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_770_000_000)

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    private func mic(_ ids: String..., playing: [String] = [], titles: [String: [String]] = [:],
                     calendar: String? = nil) -> CallEvidence {
        CallEvidence(micBundleIDs: ids, browserTitles: titles, calendarTitle: calendar, outputBundleIDs: playing)
    }

    // MARK: - What counts as a call

    func testANativeCallAppOnTheMicIsACall() {
        let call = CallDetector.call(in: mic("com.tinyspeck.slackmacgap", playing: ["com.tinyspeck.slackmacgap"]))
        XCTAssertEqual(call?.name, "Slack huddle")
        XCTAssertEqual(call?.bundleFamily, "com.tinyspeck.slackmacgap")
    }

    func testRecordingAVoiceMessageIsNotACall() {
        // Slack, WhatsApp and Telegram hold the mic for a voice message as long as
        // the user talks, but play nothing while they do.
        XCTAssertNil(CallDetector.call(in: mic("com.tinyspeck.slackmacgap")))
        XCTAssertNil(CallDetector.call(in: mic("net.whatsapp.WhatsApp", playing: ["com.apple.Music"])))
        // A call plays the other side, often from a helper process.
        XCTAssertEqual(CallDetector.call(in: mic(
            "net.whatsapp.WhatsApp", playing: ["net.whatsapp.WhatsApp.helper"]))?.name, "WhatsApp call")
        // Apps with no voice messages need no output to count.
        XCTAssertEqual(CallDetector.call(in: mic("us.zoom.xos"))?.name, "Zoom")
    }

    func testAVoiceMessageNeverStartsACallHoweverLongItRuns() {
        var detector = CallDetector()
        for second in stride(from: 0.0, through: 60, by: 2) {
            XCTAssertNil(detector.update(mic("com.tinyspeck.slackmacgap"), now: at(second)))
        }
        XCTAssertNil(detector.active)
    }

    func testAHelperProcessCountsForItsApp() {
        XCTAssertEqual(CallDetector.call(in: mic("us.zoom.xos.ZoomAudioDevice"))?.name, "Zoom")
    }

    func testAnUnknownAppOnTheMicIsNotACall() {
        XCTAssertNil(CallDetector.call(in: mic("com.apple.VoiceMemos")))
    }

    func testABrowserIsACallOnlyWhenATitleNamesAMeeting() {
        XCTAssertNil(CallDetector.call(in: mic(
            "com.google.Chrome.helper", titles: ["com.google.Chrome": ["Inbox - Gmail"]])))
        let call = CallDetector.call(in: mic(
            "com.google.Chrome.helper", titles: ["com.google.Chrome": ["Meet - abc-defg-hij"]]))
        XCTAssertEqual(call?.name, "Google Meet")
        XCTAssertEqual(call?.bundleFamily, "com.google.Chrome")
    }

    func testABrowserOnTheMicDuringACalendarMeetingIsThatMeeting() {
        let call = CallDetector.call(in: mic("com.apple.Safari", calendar: "Design review"))
        XCTAssertEqual(call?.name, "Safari call")
        XCTAssertEqual(call?.calendarTitle, "Design review")
    }

    // MARK: - A browser that plays sound

    func testABrowserOnTheMicAndPlayingSoundIsACallWithNoTitle() {
        let chrome = mic("com.google.Chrome.helper", playing: ["com.google.Chrome.helper"],
                         titles: ["com.google.Chrome": ["Inbox - Gmail"]])
        let call = CallDetector.call(in: chrome)
        XCTAssertEqual(call?.name, "Chrome call")
        XCTAssertEqual(call?.bundleFamily, "com.google.Chrome")
        // Safari plays and records from the WebKit GPU process.
        let safari = CallDetector.call(in: mic("com.apple.WebKit.GPU", playing: ["com.apple.WebKit.GPU"]))
        XCTAssertEqual(safari?.name, "Safari call")
        XCTAssertEqual(safari?.bundleFamily, "com.apple.WebKit")
        // A browser with no short name is still a call.
        let other = CallDetector.call(in: mic("com.vivaldi.Vivaldi", playing: ["com.vivaldi.Vivaldi"]))
        XCTAssertEqual(other?.name, "Browser call")
    }

    func testABrowserCallWithNoTitleIsOfferedAfterTheHold() {
        var detector = CallDetector()
        let chrome = mic("com.google.Chrome.helper", playing: ["com.google.Chrome.helper"])
        XCTAssertNil(detector.update(chrome, now: at(0)))
        XCTAssertNil(detector.update(chrome, now: at(2)))
        XCTAssertEqual(detector.update(chrome, now: at(3)), .started(
            DetectedCall(name: "Chrome call", bundleFamily: "com.google.Chrome", calendarTitle: nil)))
    }

    func testATitleStillNamesABrowserCallThatPlaysSound() {
        let call = CallDetector.call(in: mic(
            "com.google.Chrome.helper", playing: ["com.google.Chrome.helper"],
            titles: ["com.google.Chrome": ["Meet - abc-defg-hij"]]))
        XCTAssertEqual(call?.name, "Google Meet")
    }

    func testABrowserOnTheMicWithNoSoundAndNoTitleIsNotACall() {
        let chrome = mic("com.google.Chrome.helper", titles: ["com.google.Chrome": ["Inbox - Gmail"]])
        XCTAssertNil(CallDetector.call(in: chrome))
        var detector = CallDetector()
        for second in stride(from: 0.0, through: 30, by: 2) {
            XCTAssertNil(detector.update(chrome, now: at(second)))
        }
        XCTAssertNil(detector.active)
        XCTAssertEqual(detector.notes, ["Chrome on mic, no output, no title match"])
    }

    /// Chrome opens a silent output stream of its own whenever another app plays
    /// (`Media/CLAUDE.md`), so voice typing in a tab while Music plays, or while this
    /// app reads an answer aloud, must not look like a call.
    func testABrowserStreamNextToAnotherAppsSoundIsNotACall() {
        for other in ["com.apple.Music", "app.whispermaster.mac", ""] {
            let chrome = mic("com.google.Chrome.helper", playing: ["com.google.Chrome.helper", other],
                             titles: ["com.google.Chrome": ["Inbox - Gmail"]])
            XCTAssertNil(CallDetector.call(in: chrome), "other=\(other)")
            var detector = CallDetector()
            for second in stride(from: 0.0, through: 30, by: 2) {
                XCTAssertNil(detector.update(chrome, now: at(second)))
            }
            XCTAssertNil(detector.active)
            XCTAssertEqual(detector.notes, ["Chrome on mic, other app playing, no title match"])
        }
    }

    func testATitleOrACalendarMeetingStillCountsWhileAnotherAppPlays() {
        let playing = ["com.google.Chrome.helper", "com.apple.Music"]
        XCTAssertEqual(CallDetector.call(in: mic(
            "com.google.Chrome.helper", playing: playing,
            titles: ["com.google.Chrome": ["Meet - abc-defg-hij"]]))?.name, "Google Meet")
        XCTAssertEqual(CallDetector.call(in: mic(
            "com.google.Chrome.helper", playing: playing, calendar: "Standup"))?.name, "Chrome call")
    }

    func testTheDetectorSaysWhyAnAppOnTheMicWasNotOffered() {
        var detector = CallDetector()
        _ = detector.update(mic("com.tinyspeck.slackmacgap"), now: at(0))
        XCTAssertNil(detector.candidate)
        XCTAssertEqual(detector.notes, ["Slack huddle on mic, no output"])
        // Playing sound clears the note and starts the hold.
        _ = detector.update(mic("com.tinyspeck.slackmacgap", playing: ["com.tinyspeck.slackmacgap"]), now: at(2))
        XCTAssertEqual(detector.candidate?.name, "Slack huddle")
        XCTAssertEqual(detector.notes, [])
        // An ignored app says so.
        var muted = CallDetector()
        _ = muted.update(mic("us.zoom.xos"), ignoring: ["us.zoom.xos"], now: at(0))
        XCTAssertEqual(muted.notes, ["Zoom on mic, ignored"])
    }

    // MARK: - Google Meet titles

    func testAMeetTitleWithAnyDashNamesGoogleMeet() {
        for title in ["Meet - abc-defg-hij", "Meet \u{2013} abc-defg-hij", "Meet \u{2014} abc-defg-hij",
                      "meet - Design review", "abc-defg-hij", "abc-defg-hij - Google Chrome"] {
            XCTAssertEqual(MeetingAppCatalog.webMeetingName(inTitle: title), "Google Meet", title)
        }
        // A Meet tab with an en dash is a call, from the title alone.
        let call = CallDetector.call(in: mic(
            "com.google.Chrome.helper",
            titles: ["com.google.Chrome": ["Meet \u{2013} abc-defg-hij"]]))
        XCTAssertEqual(call?.name, "Google Meet")
    }

    func testOtherTitlesAreNotGoogleMeet() {
        for title in ["Inbox - Gmail", "Meeting notes", "Meet-up - Events", "Abc-defg-hij", "abcd-efgh-ijk",
                      "abc-defg-hijk"] {
            XCTAssertNil(MeetingAppCatalog.webMeetingName(inTitle: title), title)
        }
    }

    // MARK: - Safari

    func testSafariAudioFamilyProbesTheSafariWindows() {
        XCTAssertEqual(BrowserMeetingProbe.windowOwner(ofFamily: "com.apple.WebKit"), "com.apple.Safari")
        XCTAssertEqual(BrowserMeetingProbe.windowOwner(ofFamily: "com.apple.Safari"), "com.apple.Safari")
        XCTAssertEqual(BrowserMeetingProbe.windowOwner(ofFamily: "com.google.Chrome"), "com.google.Chrome")
    }

    func testANativeAppOutranksABrowser() {
        let call = CallDetector.call(in: mic(
            "com.google.Chrome", "com.microsoft.teams2",
            titles: ["com.google.Chrome": ["Meet - x"]]))
        XCTAssertEqual(call?.name, "Microsoft Teams")
    }

    func testAnIgnoredAppIsNeverOffered() {
        XCTAssertNil(CallDetector.call(
            in: mic("com.tinyspeck.slackmacgap"), ignoring: ["com.tinyspeck.slackmacgap"]))
    }

    // MARK: - Debounce

    func testStartWaitsForTheMicToStayHeld() {
        var detector = CallDetector()
        XCTAssertNil(detector.update(mic("us.zoom.xos"), now: at(0)))
        XCTAssertNil(detector.update(mic("us.zoom.xos"), now: at(2)))
        guard case .started(let call)? = detector.update(mic("us.zoom.xos"), now: at(3)) else {
            return XCTFail("expected a start after the hold")
        }
        XCTAssertEqual(call.name, "Zoom")
        // Announced once, not on every poll after.
        XCTAssertNil(detector.update(mic("us.zoom.xos"), now: at(5)))
    }

    func testAShortMicGrabNeverStartsACall() {
        var detector = CallDetector()
        XCTAssertNil(detector.update(mic("us.zoom.xos"), now: at(0)))
        XCTAssertNil(detector.update(mic(), now: at(2)))
        XCTAssertNil(detector.update(mic("us.zoom.xos"), now: at(4)))
        // The hold restarted at 4 s, so 6 s is still too soon.
        XCTAssertNil(detector.update(mic("us.zoom.xos"), now: at(6)))
    }

    func testABriefDropDoesNotEndTheCall() {
        var detector = startedDetector()
        XCTAssertNil(detector.update(mic(), now: at(10)))
        XCTAssertNil(detector.update(mic(), now: at(20)))
        XCTAssertNil(detector.update(mic("us.zoom.xos"), now: at(22)))
        // The drop timer reset when the mic came back.
        XCTAssertNil(detector.update(mic(), now: at(30)))
        XCTAssertNil(detector.update(mic(), now: at(40)))
    }

    func testTheCallEndsAfterTheMicStaysFree() {
        var detector = startedDetector()
        XCTAssertNil(detector.update(mic(), now: at(10)))
        XCTAssertEqual(detector.update(mic(), now: at(25)), .ended)
        XCTAssertNil(detector.active)
    }

    func testAnotherAppTakingTheMicEndsTheFirstCall() {
        var detector = startedDetector()
        XCTAssertNil(detector.update(mic("com.tinyspeck.slackmacgap"), now: at(10)))
        XCTAssertEqual(detector.update(mic("com.tinyspeck.slackmacgap"), now: at(25)), .ended)
    }

    func testAnotherCallAppListedFirstDoesNotHideTheCall() {
        var detector = startedDetector()
        let both = mic("com.microsoft.teams2", "us.zoom.xos")
        XCTAssertNil(detector.update(both, now: at(10)))
        XCTAssertNil(detector.update(both, now: at(40)))
        XCTAssertEqual(detector.active?.name, "Zoom")
    }

    func testSwitchingAwayFromTheMeetingTabDoesNotEndTheCall() {
        var detector = CallDetector()
        let meet = mic("com.google.Chrome.helper", titles: ["com.google.Chrome": ["Meet - abc-defg-hij"]])
        _ = detector.update(meet, now: at(0))
        XCTAssertEqual(detector.update(meet, now: at(3)), .started(
            DetectedCall(name: "Google Meet", bundleFamily: "com.google.Chrome", calendarTitle: nil)))
        // The front tab is a doc now; Chrome still holds the mic for the call.
        let docs = mic("com.google.Chrome.helper", titles: ["com.google.Chrome": ["Q3 plan - Google Docs"]])
        XCTAssertNil(detector.update(docs, now: at(10)))
        XCTAssertNil(detector.update(docs, now: at(60)))
        // And coming back to the tab is the same meeting, not a second offer.
        XCTAssertNil(detector.update(meet, now: at(62)))
        XCTAssertNotNil(detector.active)
    }

    func testACallOutlivesItsCalendarEvent() {
        var detector = CallDetector()
        let during = mic("com.apple.WebKit.GPU", calendar: "Design review")
        _ = detector.update(during, now: at(0))
        guard case .started? = detector.update(during, now: at(3)) else {
            return XCTFail("expected a start from the calendar meeting")
        }
        // The event ended but the meeting ran over: Safari still holds the mic.
        let after = mic("com.apple.WebKit.GPU")
        XCTAssertNil(detector.update(after, now: at(10)))
        XCTAssertNil(detector.update(after, now: at(60)))
        // It ends when the browser lets go.
        XCTAssertNil(detector.update(mic(), now: at(62)))
        XCTAssertEqual(detector.update(mic(), now: at(77)), .ended)
    }

    // MARK: - A call dropped during a meeting

    func testACallDroppedDuringAMeetingIsOfferedAfterItIfStillOnTheMic() {
        var detector = startedDetector()
        // The controller could not offer the call and followed it. It is not
        // announced again while it is followed.
        XCTAssertNil(detector.update(mic("us.zoom.xos"), now: at(10)))
        XCTAssertNil(detector.update(mic("us.zoom.xos"), now: at(60)))
        // The meeting ends and the controller resets the detector.
        detector.reset()
        XCTAssertNil(detector.active)
        XCTAssertNil(detector.update(mic("us.zoom.xos"), now: at(62)))
        XCTAssertNil(detector.update(mic("us.zoom.xos"), now: at(64)))
        XCTAssertEqual(detector.update(mic("us.zoom.xos"), now: at(65)), .started(
            DetectedCall(name: "Zoom", bundleFamily: "us.zoom.xos", calendarTitle: nil)))
    }

    func testACallThatEndedWhileDroppedIsNotOfferedAfterTheMeeting() {
        var detector = startedDetector()
        detector.reset()
        XCTAssertNil(detector.update(mic(), now: at(10)))
        XCTAssertNil(detector.update(mic(), now: at(40)))
        XCTAssertNil(detector.candidate)
        XCTAssertNil(detector.active)
    }

    private func startedDetector() -> CallDetector {
        var detector = CallDetector()
        _ = detector.update(mic("us.zoom.xos"), now: at(0))
        _ = detector.update(mic("us.zoom.xos"), now: at(3))
        XCTAssertNotNil(detector.active)
        return detector
    }

    // MARK: - Calendar title

    func testTheLatestStartedCalendarEventNamesTheMeeting() {
        func event(_ title: String, start: TimeInterval, end: TimeInterval, allDay: Bool = false) -> DayEvent {
            DayEvent(id: title, title: title, start: at(start), end: at(end), isAllDay: allDay,
                     calendarTitle: "Work", sourceTitle: "Google", instanceLabel: "Work", joinURL: nil)
        }
        let events = [
            event("Focus", start: -3600, end: 3600),
            event("Standup", start: -60, end: 900),
            event("Holiday", start: -86_400, end: 86_400, allDay: true),
            event("Later", start: 600, end: 1200),
        ]
        XCTAssertEqual(MeetingController.calendarMeetingTitle(in: events, at: t0), "Standup")
        XCTAssertNil(MeetingController.calendarMeetingTitle(in: [events[3]], at: t0))
    }
}

final class MeetingStartHelpersTests: XCTestCase {
    func testMicHolderPrefersANativeAppOverABrowser() {
        XCTAssertEqual(
            CallDetector.micHolderFamily(in: ["com.google.Chrome.helper", "us.zoom.xos.ZoomAudioDevice"]),
            "us.zoom.xos")
        XCTAssertEqual(CallDetector.micHolderFamily(in: ["com.google.Chrome.helper"]), "com.google.Chrome")
        XCTAssertNil(CallDetector.micHolderFamily(in: ["com.apple.VoiceMemos"]))
    }

    func testSoundGateSeesOnlyANonZeroSample() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                 channels: 2, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64))
        buffer.frameLength = 64
        for ch in 0..<2 { memset(buffer.floatChannelData![ch], 0, 64 * 4) }
        let gate = SoundGate()
        XCTAssertFalse(gate.firstSound(in: buffer))
        buffer.floatChannelData![1][10] = 0.01
        XCTAssertTrue(gate.firstSound(in: buffer))
        XCTAssertFalse(gate.firstSound(in: buffer))
    }
}
