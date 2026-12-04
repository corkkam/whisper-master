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
        console.drafts.setNote("Warm on launch", for: "t-1")
        console.drafts.lastSent = "Earlier task"
        console.start()
        console.stop()
        console.start()
        console.stop()
        XCTAssertEqual(console.drafts.draft, "Cut the latency")
        XCTAssertEqual(console.drafts.note(for: "t-1"), "Warm on launch")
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
        // The Stage keeps the note, because a note answers one plan and the Stage knows which.
        let stage = try code("UI/Crew/CrewStageView.swift")
        XCTAssertTrue(stage.contains("console.drafts.note(for: task.id)"))
        XCTAssertTrue(stage.contains("console.drafts.setNote($0, for: task.id)"))
    }

    /// The page sets the focus only through `console.focusTarget()`, which holds back from a field that has text.
    /// Follow up sets text and focus in one action and may set `.task`: the caret lands at the end.
    func testThePageSetsTheFocusOnlyThroughFocusTarget() throws {
        let page = try code("UI/Crew/CrewConsoleView.swift")
        let assigns = page.components(separatedBy: "\n").filter { $0.contains("focus = ") && !$0.contains("///") }
        XCTAssertEqual(assigns.count, 3, "\(assigns)")
        for line in assigns {
            XCTAssertTrue(line.contains("console.focusTarget()") || line.contains("focus = .task }"), line)
        }
    }

    /// A field that is built again drops its focus. The task box is one field in one place in both forms.
    func testTheComposerHasOneFieldInOnePlace() throws {
        let composer = try code("UI/Crew/CrewComposer.swift")
        XCTAssertEqual(composer.components(separatedBy: "field(compact:").count - 1, 2, "one call and its definition")
        XCTAssertTrue(composer.contains("field(compact: oneRow)"))
    }

    func testTheNoteFieldHasAnAccessibilityLabel() throws {
        XCTAssertTrue(try code("UI/Crew/CrewStageView.swift").contains(#".accessibilityLabel("Note for the plan")"#))
    }

    // MARK: The note answers one plan

    func testANoteAnswersTheOnePlanItWasTypedOn() {
        let drafts = CrewDraft()
        drafts.setNote("Warm on launch", for: "t-1")
        XCTAssertEqual(drafts.note(for: "t-1"), "Warm on launch")
        XCTAssertEqual(drafts.note(for: "t-2"), "", "plan B does not show or send the note of plan A")
        drafts.clearNote(for: "t-2")
        XCTAssertEqual(drafts.note(for: "t-1"), "Warm on launch", "Approve on plan B leaves the note of plan A")
        drafts.setNote("For B", for: "t-2")
        XCTAssertEqual(drafts.note(for: "t-1"), "", "one note is kept: the new one replaces it")
        drafts.clearNote(for: "t-2")
        XCTAssertEqual(drafts.note(for: "t-2"), "")
        XCTAssertNil(drafts.noteTaskID)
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

    /// A field that takes the focus from code selects all its text, so the next key replaces it. The target is
    /// nil for a field that holds text, and it is the same as before for an empty one.
    func testFocusHoldsBackFromAFieldThatHoldsText() {
        let waiting = task()
        let steps = [CrewSetupStep(kind: .claude, done: false)]
        // (stage, draft, note, target)
        let table: [(CrewStage, String, String, CrewFocus?)] = [
            (.idle, "", "", .task), (.idle, "Cut the latency", "", nil),
            (.finished(waiting), "", "", .task), (.finished(waiting), "Cut the latency", "", nil),
            (.deciding(waiting), "", "", .note), (.deciding(waiting), "", "Warm on launch", nil),
            // The task box and the note are two fields: a draft does not hold the note back.
            (.deciding(waiting), "Cut the latency", "", .note),
            // A note without a plan on the Stage is not in a field that could take the focus.
            (.idle, "", "Warm on launch", .task),
            (.running, "Cut the latency", "", nil), (.external, "", "", nil), (.setup(steps), "", "", nil),
        ]
        for (stage, draft, note, target) in table {
            XCTAssertEqual(CrewFocus.target(stage: stage, stopped: false, draft: draft, note: note), target,
                           "\(stage) draft '\(draft)' note '\(note)'")
            XCTAssertNil(CrewFocus.target(stage: stage, stopped: true, draft: draft, note: note), "stopped \(stage)")
        }
    }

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
