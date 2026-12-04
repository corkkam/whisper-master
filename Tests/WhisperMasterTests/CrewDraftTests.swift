import XCTest

@testable import WhisperMaster

/// What the person typed on the Crew page: where it lives, what "Follow up" writes and where the focus goes.
@MainActor
final class CrewDraftTests: XCTestCase {
    private var root: URL!
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = try CrewTestFiles.makeFolder()
        suite = "crew-draft-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    /// A console with no project, a CLI that answers nothing and a launcher that must not run.
    private func makeConsole() -> CrewConsole {
        let home = root.appendingPathComponent("home")
        let crewHome = root.appendingPathComponent("crew-home")
        let runs = CrewRuns(crewHome: crewHome, home: home) { _, _, _ in
            XCTFail("no test here starts a run")
            return CrewRuns.Output(status: 1, stdout: "", stderr: "")
        }
        let cli = CrewCLI(shim: crewHome.appendingPathComponent("bin/crew"), home: home,
                          launch: { _, _, _ in CrewCLI.Result(status: 1, text: "") })
        return CrewConsole(agents: CrewAgents(crewHome: crewHome), runs: runs, history: CrewHistory(), cli: cli,
                           defaults: defaults, home: home, summaryDelay: .zero)
    }

    private func task(branch: String? = nil, pr: String? = nil, title: String = "Fix the chord") -> CrewTask {
        var task = CrewTask(id: "t-1", project: "/p", title: title, state: .changed,
                            at: Date(timeIntervalSince1970: 0), costUSD: 0, runCount: 1)
        var object: [String: Any] = ["v": 1]
        if let branch { object["branch"] = branch }
        if let pr { object["pr"] = pr }
        task.record = CrewRunRecord(data: try! JSONSerialization.data(withJSONObject: object))
        return task
    }

    // MARK: Where the text lives

    /// The Coding page is built again when the person comes back to it, and `onDisappear` stops the console.
    func testTheDraftAndTheNoteSurviveAStopAndAStart() {
        let console = makeConsole()
        console.drafts.draft = "Cut the latency"
        console.drafts.note = "Warm on launch"
        console.drafts.lastSent = "Earlier task"
        console.start()
        console.stop()
        console.start()
        console.stop()
        XCTAssertEqual(console.drafts.draft, "Cut the latency")
        XCTAssertEqual(console.drafts.note, "Warm on launch")
        XCTAssertEqual(console.drafts.lastSent, "Earlier task")
    }

    private var sources: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperMaster")
    }

    /// The code of a file, without its comments.
    private func code(_ path: String) throws -> String {
        try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// A `@State` in a view dies with the view. The text is in `CrewDraft`, which the console owns.
    func testNoViewKeepsTheDraftOrTheNoteInState() throws {
        for path in ["UI/Crew/CrewConsoleView.swift", "UI/Crew/CrewComposer.swift", "UI/Crew/CrewStageView.swift",
                     "UI/Crew/CrewPlanDetails.swift", "UI/Crew/CrewTaskList.swift"] {
            let text = try code(path)
            XCTAssertNil(text.range(of: #"@State[^\n]*\b(draft|note|lastSent)\b"#, options: .regularExpression), path)
        }
        let page = try code("UI/Crew/CrewConsoleView.swift")
        XCTAssertTrue(page.contains("Bindable(console.drafts).draft"))
        XCTAssertTrue(page.contains("Bindable(console.drafts).note"))
    }

    // MARK: Follow up

    func testFollowUpNamesTheTaskItsBranchAndItsPullRequest() {
        XCTAssertEqual(CrewDraft.followUp(for: task(branch: "feature/chord-warm", pr: "https://github.com/o/r/pull/101")),
                       "Follow up on \"Fix the chord\" (branch feature/chord-warm, PR #101): ")
        XCTAssertEqual(CrewDraft.followUp(for: task(branch: "feature/chord-warm")),
                       "Follow up on \"Fix the chord\" (branch feature/chord-warm): ")
        XCTAssertEqual(CrewDraft.followUp(for: task(pr: "https://github.com/o/r/pull/7")),
                       "Follow up on \"Fix the chord\" (PR #7): ")
        XCTAssertEqual(CrewDraft.followUp(for: task()), "Follow up on \"Fix the chord\": ")
    }

    func testFollowUpOfATaskWithNoRecordNamesOnlyTheTask() {
        let bare = CrewTask(id: "t-1", project: "/p", title: "t-1", state: .noChange, at: Date(), costUSD: 0, runCount: 1)
        XCTAssertEqual(CrewDraft.followUp(for: bare), "Follow up on \"t-1\": ")
    }

    /// The text goes into the box and on to a prompt, so the branch is checked here again.
    func testFollowUpDropsABranchThatIsNotOnePlainRefName() throws {
        var unsafe = task(branch: "feature/x")
        unsafe.record?.branch = "-rf; id"
        XCTAssertEqual(CrewDraft.followUp(for: unsafe), "Follow up on \"Fix the chord\": ")
        unsafe.record?.branch = "a..b"
        XCTAssertEqual(CrewDraft.followUp(for: unsafe), "Follow up on \"Fix the chord\": ")
    }

    // MARK: Focus

    func testFocusFollowsTheStageAndNeverFightsAStopOrARun() {
        let waiting = task()
        let steps = [CrewSetupStep(kind: .claude, done: false)]
        let table: [(CrewStage, CrewFocus?)] = [
            (.idle, .task), (.finished(waiting), .task), (.deciding(waiting), .note),
            (.running, nil), (.external, nil), (.setup(steps), nil),
        ]
        for (stage, target) in table {
            XCTAssertEqual(CrewFocus.target(stage: stage, stopped: false), target, "\(stage)")
            XCTAssertNil(CrewFocus.target(stage: stage, stopped: true), "stopped \(stage)")
        }
    }
}
