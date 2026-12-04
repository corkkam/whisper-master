import XCTest

@testable import WhisperMaster

/// How a Crew task ends for the person: the pure route, the stored choice, and the wiring in the view model.
@MainActor
final class CrewTellMeTests: XCTestCase {
    private typealias Route = (notch: Bool, voice: Bool)

    /// No chime and no voice in a test, and the defaults of this process as they were after it.
    private func quiet(_ state: AppState) {
        let (sound, speech) = (state.soundEnabled, state.speakAnswersEnabled)
        state.soundEnabled = false
        state.speakAnswersEnabled = false
        addTeardownBlock { @MainActor in
            state.soundEnabled = sound
            state.speakAnswersEnabled = speech
            state.clearAnswerLog()
        }
    }

    private func route(spoken: Bool, _ pref: CrewTellMe, watching: Bool) -> Route {
        CrewTellMe.route(spoken: spoken, pref: pref, watching: watching)
    }

    /// The whole matrix: a task you spoke, three choices, watching or not.
    func testTheRouteMatrix() {
        for pref in CrewTellMe.allCases {
            for watching in [false, true] {
                let spoken = route(spoken: true, pref, watching: watching)
                XCTAssertTrue(spoken.notch, "a spoken task shows, \(pref) \(watching)")
                XCTAssertTrue(spoken.voice, "a spoken task never loses its voice, \(pref) \(watching)")
            }
        }
        // A typed task while the Coding page is on screen: the log alone.
        for pref in CrewTellMe.allCases {
            let typed = route(spoken: false, pref, watching: true)
            XCTAssertFalse(typed.notch, "watching, \(pref)")
            XCTAssertFalse(typed.voice, "watching, \(pref)")
        }
        XCTAssertEqual(route(spoken: false, .quiet, watching: false).notch, false)
        XCTAssertEqual(route(spoken: false, .quiet, watching: false).voice, false)
        XCTAssertEqual(route(spoken: false, .notch, watching: false).notch, true)
        XCTAssertEqual(route(spoken: false, .notch, watching: false).voice, false)
        XCTAssertEqual(route(spoken: false, .notchAndVoice, watching: false).notch, true)
        XCTAssertEqual(route(spoken: false, .notchAndVoice, watching: false).voice, true)
    }

    /// No route speaks with no notch: the voice rides the notch card.
    func testTheVoiceNeverComesWithoutTheNotch() {
        for spoken in [false, true] {
            for pref in CrewTellMe.allCases {
                for watching in [false, true] {
                    let result = route(spoken: spoken, pref, watching: watching)
                    XCTAssertTrue(result.notch || !result.voice, "\(spoken) \(pref) \(watching)")
                }
            }
        }
    }

    func testTitlesAndRawValues() {
        XCTAssertEqual(CrewTellMe.allCases.map(\.title), ["Quiet", "Notch", "Notch and voice"])
        XCTAssertEqual(CrewTellMe.allCases.map(\.rawValue), ["quiet", "notch", "notchAndVoice"])
    }

    // MARK: In the view model

    /// `onResult` shows or does not show on the notch as the route says, and a notice always shows.
    func testTheViewModelRoutesTheResultAndAlwaysShowsANotice() {
        let viewModel = DictationViewModel()
        let state = viewModel.state
        let runs = state.agents.crewRuns
        let console = state.agents.crewConsole
        let saved = console.tellMe
        addTeardownBlock { console.setTellMe(saved) }
        quiet(state)

        var watching = false
        viewModel.crewConsoleWatching = { watching }
        func shows(spoken: Bool) -> Bool {
            state.activeDaySummary = nil
            state.daySummaryAt = nil
            runs.onResult?("Fix it", "Fixed.", "Crew · app", spoken)
            return state.activeDaySummary?.headline == "Fixed."
        }

        console.setTellMe(.notch)
        XCTAssertTrue(shows(spoken: false), "a typed task, Notch")
        watching = true
        XCTAssertFalse(shows(spoken: false), "a typed task while watching")
        XCTAssertTrue(shows(spoken: true), "a spoken task shows while watching")
        watching = false
        console.setTellMe(.quiet)
        XCTAssertFalse(shows(spoken: false), "a typed task, Quiet")
        XCTAssertTrue(shows(spoken: true), "a spoken task shows under Quiet")

        // A refusal of a notch Approve, and a click on a face, show under Quiet and while watching.
        watching = true
        state.activeDaySummary = nil
        runs.onNotice?("Fix it", CrewRuns.allStoppedNotice, "Crew · app")
        XCTAssertEqual(state.activeDaySummary?.headline, CrewRuns.allStoppedNotice)
        XCTAssertFalse(state.daySummaryWasSpoken, "a notice never speaks")
    }

    /// A quiet end still lands in the log.
    func testAQuietEndIsStillLogged() {
        let viewModel = DictationViewModel()
        let state = viewModel.state
        let console = state.agents.crewConsole
        let saved = console.tellMe
        addTeardownBlock { console.setTellMe(saved) }
        quiet(state)
        console.setTellMe(.quiet)
        let before = state.answerLog.count
        state.agents.crewRuns.onResult?("Fix it", "Fixed.", "Crew · app", false)
        XCTAssertEqual(state.answerLog.count, before + 1)
        XCTAssertNil(state.activeDaySummary)
    }

    // MARK: The wire from the route to the notch, the chime and the voice

    /// A source scan, as for the hand-off below: a view model test runs with speech and sound off, so it cannot
    /// see a wire that ignores `route.voice` or the chime. A speaking test would make a real sound.
    func testTheViewModelPassesTheRouteToTheNotchTheChimeAndTheVoice() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(
            contentsOf: root.appendingPathComponent("Sources/WhisperMaster/App/DictationViewModel.swift"),
            encoding: .utf8)
        func flat(_ part: Substring) -> String { part.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

        let start = try XCTUnwrap(text.range(of: "crewRuns.onResult = {"))
        let end = try XCTUnwrap(text.range(of: "crewRuns.onNotice = {", range: start.upperBound..<text.endIndex))
        let result = flat(text[start.upperBound..<end.lowerBound])
        XCTAssertTrue(result.contains("CrewTellMe.route( spoken: spoken, pref: self.state.agents.crewConsole.tellMe"))
        XCTAssertTrue(result.contains("showOnNotch: route.notch, speak: route.voice)"), "the route reaches presentAnswer")

        let noticeEnd = try XCTUnwrap(text.range(of: "\n    }\n", range: end.upperBound..<text.endIndex))
        XCTAssertTrue(flat(text[end.upperBound..<noticeEnd.lowerBound]).contains("speak: false)"), "a notice never speaks")

        let body = try XCTUnwrap(text.range(of: "private func presentAnswer("))
        let bodyEnd = try XCTUnwrap(text.range(of: "static func bandLine", range: body.upperBound..<text.endIndex))
        let present = text[body.upperBound..<bodyEnd.lowerBound]
        let gate = try XCTUnwrap(present.range(of: "guard showOnNotch else { return }"))
        let chime = try XCTUnwrap(present.range(of: "Feedback.delivered("))
        let voice = try XCTUnwrap(present.range(of: "speak && speakAnswer("))
        XCTAssertLessThan(gate.lowerBound, chime.lowerBound, "no chime without the notch")
        XCTAssertLessThan(gate.lowerBound, voice.lowerBound, "no voice without the notch")
    }

    // MARK: The voice hand-off says that the task was spoken

    /// A source scan: the live environment must start the Crew task as spoken. A real `CrewRuns` would run the
    /// installed kit, so no test calls it.
    func testTheVoiceHandOffPassesSpokenTrue() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(
            contentsOf: root.appendingPathComponent("Sources/WhisperMaster/Connectors/Tools/DelegateTools.swift"),
            encoding: .utf8)
        XCTAssertTrue(text.contains("crewRuns.start(task, project: folder, spoken: true)"))
        // Nothing else in Sources starts a run and leaves `spoken` at its default, except the console.
        let sources = root.appendingPathComponent("Sources/WhisperMaster")
        let urls = (FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.allObjects ?? [])
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        var starts: [String] = []
        for url in urls {
            let file = try String(contentsOf: url, encoding: .utf8)
            if file.contains("runs.start(") || file.contains("Runs.start(") { starts.append(url.lastPathComponent) }
        }
        XCTAssertEqual(Set(starts), ["DelegateTools.swift", "CrewConsole.swift"])
    }
}
