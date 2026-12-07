import XCTest
@testable import WhisperMaster

/// The console is wired into the app: the controller makes it, and the page opening and closing
/// reaches `AppState.crewConsoleOpen`, which `AppDelegate` reads to keep the Crew reader running
/// while the faces are off.
@MainActor
final class CrewConsoleWiringTests: XCTestCase {
    func testOpeningThePageSetsTheFlagAndClosingClearsIt() {
        let state = AppState()
        XCTAssertFalse(state.crewConsoleOpen)
        state.agents.crewConsole.start()
        XCTAssertTrue(state.crewConsoleOpen)
        state.agents.crewConsole.stop()
        XCTAssertFalse(state.crewConsoleOpen)
    }

    /// The next account must not approve a plan that the last one left waiting.
    func testSignOutDropsTheWaitingPlanAndItsCard() {
        let viewModel = DictationViewModel()
        let runs = viewModel.state.agents.crewRuns
        runs.seedForSnapshot(waiting: CrewRuns.Run(task: "Cut it", project: "/p", taskID: "t-1"),
                             question: "Which?", lastResult: "Plan.")
        XCTAssertNotNil(runs.pending)
        viewModel.handleSignOut()
        XCTAssertNil(runs.pending)
        XCTAssertNil(runs.card)
        XCTAssertNil(runs.ask)
    }

    func testTheConsoleWorksOnTheCrewThatTheControllerOwns() {
        let state = AppState()
        state.agents.crew.pinnedProject = "/Users/you/code/app"
        // `DelegateTools` reads `agents.crew.project`, which needs no running reader and no faces.
        XCTAssertEqual(state.agents.crew.project, "/Users/you/code/app")
        XCTAssertEqual(state.agents.crewConsole.project, state.agents.crew.project)
    }
}
