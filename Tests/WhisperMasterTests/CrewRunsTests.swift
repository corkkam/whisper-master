import XCTest
@testable import WhisperMaster

/// `CrewRuns`: what `crew run` gets, what a result turns into, and the question loop.
/// A stub launcher stands in for the process, so no test starts `crew` or `claude`.
@MainActor
final class CrewRunsTests: XCTestCase {
    /// What the stub saw: the arguments, the folder, and the task file's text.
    private actor Calls {
        var seen: [(arguments: [String], folder: String, task: String)] = []
        func add(_ arguments: [String], _ folder: String, _ task: String) {
            seen.append((arguments, folder, task))
        }
    }

    private var crewHome: URL!
    private var project: URL!

    override func setUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("crew-runs-\(UUID().uuidString)")
        crewHome = root.appendingPathComponent("crew-home")
        project = root.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: crewHome.appendingPathComponent("bin"),
                                                withIntermediateDirectories: true)
        let shim = crewHome.appendingPathComponent("bin/crew")
        try CrewTestFiles.shim().write(to: shim, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.path)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: crewHome.deletingLastPathComponent())
    }

    /// Runs answer from `outputs` in order and record what they were given.
    private func makeRuns(_ outputs: [String], calls: Calls) -> CrewRuns {
        let queue = OutputQueue(outputs)
        return CrewRuns(crewHome: crewHome, home: crewHome) { arguments, folder, _ in
            let file = arguments[arguments.firstIndex(of: "--file")! + 1]
            let task = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""
            await calls.add(arguments, folder, task)
            return CrewRuns.Output(status: 0, stdout: await queue.next(), stderr: "")
        }
    }

    private actor OutputQueue {
        var items: [String]
        init(_ items: [String]) { self.items = items }
        func next() -> String { items.isEmpty ? "" : items.removeFirst() }
    }

    private func writePlan(task: String, question: String) throws {
        let folder = project.appendingPathComponent(".crew/tasks/\(task)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "## Goal\nShorter headline.\n\n## Open question\n\(question)\n\n## Steps\n1. Edit.\n"
            .write(to: folder.appendingPathComponent("plan.md"), atomically: true, encoding: .utf8)
    }

    /// One row of the project's ledger, as the kit writes it. The time is now unless a test says otherwise.
    private func appendRow(_ kind: String, task: String, run id: String, result: String? = nil,
                           at date: Date = Date(), pid: Int32? = nil) throws {
        var row: [String: Any] = ["t": kind, "v": 1, "ts": CrewEvent.format(date), "run_id": id, "task_id": task,
                                  "purpose": "task", "agent": "lead"]
        if let result { row["crew_result"] = result; row["outcome"] = "ok" }
        if let pid { row["pid"] = Int(pid) }
        let file = project.appendingPathComponent(".crew/ledger.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = String(decoding: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), as: UTF8.self)
        try CrewTestFiles.append(line + "\n", to: file)
    }

    private func setStop(global: Bool? = nil, project inProject: Bool? = nil) throws {
        func set(_ on: Bool, _ file: URL) throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if on { try "stopped\n".write(to: file, atomically: true, encoding: .utf8) }
            else { try? FileManager.default.removeItem(at: file) }
        }
        if let global { try set(global, crewHome.appendingPathComponent("STOP")) }
        if let inProject { try set(inProject, project.appendingPathComponent(".crew/STOP")) }
    }

    /// `<project>/.crew/crew.json` as the test says it. Nil removes the file.
    private func setCrewJSON(_ text: String?) throws {
        let file = project.appendingPathComponent(".crew/crew.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let text { try text.write(to: file, atomically: true, encoding: .utf8) } else { try? FileManager.default.removeItem(at: file) }
    }

    private let pinnedJSON = #"{"budget":{"config_dir":"~/.claude-shob"},"agents":[]}"#
    private let unpinnedJSON = #"{"budget":{"account":"default"},"agents":[]}"#

    // MARK: Pure parts

    func testResultLineIsReadAndRemoved() {
        let r = CrewResult(output: "Plan ready.\n\n{\"crew_result\": \"needs_approval\", \"task_id\": \"t-1\", \"pr\": null}\n")
        XCTAssertEqual(r.word, "needs_approval")
        XCTAssertEqual(r.taskID, "t-1")
        XCTAssertEqual(r.text, "Plan ready.")
        XCTAssertNil(CrewResult(output: "no line").word)
    }

    func testPlanSections() {
        let plan = "## Goal\nX\n\n## Open question\nWhich line?\n\n## Steps\n1. Y\n"
        XCTAssertEqual(CrewRuns.section("Open question", inPlan: plan), "Which line?")
        XCTAssertEqual(CrewRuns.section("Goal", inPlan: plan), "X")
        XCTAssertNil(CrewRuns.section("Open question", inPlan: "## Open question\nNone.\n## Steps\n"))
        XCTAssertNil(CrewRuns.section("Open question", inPlan: "## Goal\nX\n"))
    }

    func testAFastPathPlanAsksToApproveItsGoal() async throws {
        let folder = project.appendingPathComponent(".crew/tasks/t-5")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "## Goal\nAppend one line.\n\n## Route\nFast path.\n"
            .write(to: folder.appendingPathComponent("plan.md"), atomically: true, encoding: .utf8)
        let runs = makeRuns(["I stopped.\n{\"crew_result\": \"needs_approval\", \"task_id\": \"t-5\"}"], calls: Calls())
        XCTAssertNil(runs.start("Append one line", project: project.path))
        await runs.job?.value
        guard case .choice(let choice)? = runs.ask else { return XCTFail("no card") }
        XCTAssertEqual(choice.primary?.text, "Approve this plan?\nAppend one line.")
    }

    func testFirstParagraphDropsTerminalCommands() {
        let text = "Atlas stopped at the gate.\ncrew run --task-id t-1 --approved \"x\"\n\nMore."
        XCTAssertEqual(CrewRuns.firstParagraph(text), "Atlas stopped at the gate.")
    }

    func testTaskGoesInAFileAndApprovalAddsTheFlags() {
        XCTAssertEqual(CrewRuns.arguments(shim: "/c", taskFile: "/f", taskID: nil),
                       ["/c", "run", "--quiet", "--file", "/f"])
        XCTAssertEqual(CrewRuns.arguments(shim: "/c", taskFile: "/f", taskID: "t-1"),
                       ["/c", "run", "--quiet", "--file", "/f", "--task-id", "t-1", "--approved"])
    }

    func testEnvironmentIsAllowlisted() {
        let home = URL(fileURLWithPath: "/Users/x")
        let env = CrewRuns.environment(
            home: home, claude: URL(fileURLWithPath: "/Users/x/.local/bin/claude"),
            inherited: ["ANTHROPIC_API_KEY": "k", "CLAUDECODE": "1", "USER": "x", "LANG": "en_GB.UTF-8"])
        XCTAssertNil(env["ANTHROPIC_API_KEY"])
        XCTAssertNil(env["CLAUDECODE"])
        XCTAssertEqual(env["USER"], "x")
        XCTAssertEqual(env["CREW_CLAUDE_BIN"], "/Users/x/.local/bin/claude")
        XCTAssertTrue(env["PATH"]!.hasPrefix("/Users/x/.crew/bin:/Users/x/.local/bin:"))
    }

    func testScratchProjectsAreSkipped() {
        XCTAssertTrue(CrewAgents.isScratch("/private/var/folders/lq/x/T/crew-smoke.1/repo"))
        XCTAssertFalse(CrewAgents.isScratch("/Users/x/code/typing-sucks"))
    }

    // MARK: The question loop

    func testNeedsApprovalRaisesTheCardAndApproveContinues() async throws {
        try writePlan(task: "t-9", question: "Which headline?")
        let calls = Calls()
        let runs = makeRuns([
            "Plan ready.\n{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}",
            "Done: headline changed.\n{\"crew_result\": \"changed\", \"task_id\": \"t-9\"}",
        ], calls: calls)
        var shown: [String] = []
        runs.onResult = { _, text, _, _ in shown.append(text) }

        XCTAssertNil(runs.start("Shorten the hero headline", project: project.path))
        await runs.job?.value
        guard case .choice(let choice)? = runs.ask else { return XCTFail("no card") }
        XCTAssertEqual(choice.primary?.text, "Which headline?")
        XCTAssertEqual(choice.primary?.options, [CrewRuns.approve, CrewRuns.notNow])
        XCTAssertEqual(runs.pending?.taskID, "t-9")

        runs.answer(choice, selected: [CrewRuns.approve])
        await runs.job?.value
        let seen = await calls.seen
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen[0].folder, project.path)
        XCTAssertEqual(seen[0].task, "Shorten the hero headline")
        XCTAssertEqual(Array(seen[1].arguments.suffix(3)), ["--task-id", "t-9", "--approved"])
        XCTAssertTrue(seen[1].task.contains("approved"))
        XCTAssertNil(runs.ask)
        XCTAssertNil(runs.pending)
        XCTAssertEqual(shown, ["Done: headline changed."])
    }

    /// The consent is the Approve click. A spoken hand-off while a plan waits is not an answer: it starts
    /// nothing, says so, and leaves the plan and its card as they were.
    func testASpokenTaskWhileWaitingStartsNothingAndNeverApproves() async throws {
        let calls = Calls()
        let runs = makeRuns([
            "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-2\"}",
            "{\"crew_result\": \"changed\", \"task_id\": \"t-2\"}",
        ], calls: calls)
        XCTAssertNil(runs.start("Pick a headline", project: project.path))
        await runs.job?.value
        let card = runs.card
        XCTAssertNotNil(runs.ask)

        XCTAssertEqual(runs.start("no, don't do that", project: "/somewhere/else"), CrewRuns.planWaits)
        XCTAssertEqual(runs.startRefusal(), CrewRuns.planWaits)
        XCTAssertNil(runs.running)
        XCTAssertEqual(runs.pending?.taskID, "t-2")
        XCTAssertEqual(runs.card, card)
        XCTAssertNotNil(runs.ask, "the card is still up")
        var seen = await calls.seen
        XCTAssertEqual(seen.count, 1, "nothing was started")

        // Only the click passes --approved, and a note rides along as the answer.
        XCTAssertNil(runs.approvePending(answer: "  Use the second one "))
        await runs.job?.value
        seen = await calls.seen
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen[1].folder, project.path, "the approval goes to the waiting task's project")
        XCTAssertTrue(seen[1].task.hasPrefix("Pick a headline"))
        XCTAssertTrue(seen[1].task.contains("The owner's answer to the open question: Use the second one"))
        XCTAssertEqual(Array(seen[1].arguments.suffix(3)), ["--task-id", "t-2", "--approved"])
        XCTAssertFalse(seen[0].arguments.contains("--approved"))
        XCTAssertEqual(runs.approvePending(), CrewRuns.planGone, "no plan waits any more")
    }

    /// One check for every start: STOP and a run from a terminal refuse the voice hand-off and the notch
    /// Approve as they refuse the console, and a refused Approve keeps the plan.
    func testTheSharedCheckRefusesEveryWayToStart() async throws {
        let calls = Calls()
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-3\"}"], calls: calls)
        // Nothing wired, no poll: the check reads the files itself.
        try setStop(global: true)
        XCTAssertEqual(runs.start("Task", project: project.path), CrewRuns.allStoppedNotice)
        try setStop(global: false, project: true)
        XCTAssertEqual(runs.start("Task", project: project.path), CrewRuns.projectStoppedNotice)
        XCTAssertNil(runs.refusal(project: "/another/project"), "a STOP in one project does not stop another")
        try setStop(project: false)
        try appendRow("reserve", task: "t-term", run: "r-term")
        XCTAssertEqual(runs.start("Task", project: project.path), CrewRuns.terminalRunNotice)
        XCTAssertEqual(runs.approveExisting(taskID: "t-8", project: project.path, goal: "Other"),
                       CrewRuns.terminalRunNotice)
        try appendRow("run", task: "t-term", run: "r-term", result: "changed")
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        guard case .choice(let choice)? = runs.ask else { return XCTFail("no card") }
        var shown: [String] = []
        runs.onNotice = { _, text, _ in shown.append(text) }

        try setStop(global: true)
        runs.answer(choice, selected: [CrewRuns.approve])
        XCTAssertEqual(shown, [CrewRuns.allStoppedNotice], "the notch says why")
        XCTAssertEqual(runs.pending?.taskID, "t-3", "a refused Approve keeps the plan")
        XCTAssertNotNil(runs.card)
        XCTAssertNil(runs.ask, "like Skip: the card leaves the notch and a click on a face brings it back")
        XCTAssertNil(runs.running)
        XCTAssertEqual(runs.approvePending(), CrewRuns.allStoppedNotice)
        try setStop(global: false)
        try appendRow("reserve", task: "t-term", run: "r-term-2")
        XCTAssertEqual(runs.approvePending(), CrewRuns.terminalRunNotice)
        let seen = await calls.seen
        XCTAssertEqual(seen.count, 1, "no second writer, no run under STOP")
    }

    // MARK: The login pin

    /// A project whose `crew.json` names no login starts nothing, whoever asks: the console, the voice hand-off, the
    /// notch Approve and the Approve of a plan from a terminal. A pinned project goes.
    func testAnUnpinnedProjectRefusesEveryWayToStart() async throws {
        let calls = Calls()
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-3\"}", "Done."], calls: calls)
        try setCrewJSON(unpinnedJSON)
        XCTAssertEqual(runs.start("Task", project: project.path), CrewRuns.notPinnedNotice)
        XCTAssertEqual(runs.refusal(project: project.path), CrewRuns.notPinnedNotice)
        XCTAssertEqual(runs.approveExisting(taskID: "t-8", project: project.path, goal: "Other"), CrewRuns.notPinnedNotice)
        runs.currentProject = { self.project.path }
        XCTAssertEqual(runs.startRefusal(), CrewRuns.notPinnedNotice, "the voice hand-off asks about the console's project")
        var seen = await calls.seen.count
        XCTAssertEqual(seen, 0)

        try setCrewJSON(pinnedJSON)
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        guard case .choice(let choice)? = runs.ask else { return XCTFail("no card") }
        var shown: [String] = []
        // A refused notch Approve is a notice: it shows on the notch and never speaks.
        runs.onNotice = { _, text, _ in shown.append(text) }

        // The pin goes away after the plan came. The notch Approve and the console's both read the file at the click.
        try setCrewJSON(unpinnedJSON)
        runs.answer(choice, selected: [CrewRuns.approve])
        XCTAssertEqual(shown, [CrewRuns.notPinnedNotice], "the notch says why")
        XCTAssertEqual(runs.pending?.taskID, "t-3", "a refused Approve keeps the plan")
        XCTAssertEqual(runs.approvePending(), CrewRuns.notPinnedNotice)
        seen = await calls.seen.count
        XCTAssertEqual(seen, 1, "no second run on a project with no login")

        try setCrewJSON(pinnedJSON)
        XCTAssertNil(runs.approvePending())
        await runs.job?.value
        seen = await calls.seen.count
        XCTAssertEqual(seen, 2)
    }

    /// Every way that the file names no folder is a refusal. Every way that it cannot be read is not: the kit then
    /// refuses on its own, and the app does not claim what it does not know.
    func testOnlyAFileThatNamesNoLoginRefuses() throws {
        let runs = makeRuns([], calls: Calls())
        XCTAssertNil(runs.refusal(project: project.path), "no file")
        for json in ["{not json", "[]", "", #""x""#] {
            try setCrewJSON(json)
            XCTAssertNil(runs.refusal(project: project.path), json)
        }
        for json in [#"{}"#, #"{"budget":null}"#, #"{"budget":{"config_dir":""}}"#, #"{"budget":{"config_dir":9}}"#,
                     #"{"budget":{"config_dir":"  "}}"#] {
            try setCrewJSON(json)
            XCTAssertEqual(runs.refusal(project: project.path), CrewRuns.notPinnedNotice, json)
        }
        try setCrewJSON(pinnedJSON)
        XCTAssertNil(runs.refusal(project: project.path))
        // A STOP is named before the pin, and the kit floor before both.
        try setCrewJSON(unpinnedJSON)
        try setStop(global: true)
        XCTAssertEqual(runs.refusal(project: project.path), CrewRuns.allStoppedNotice)
        try setStop(global: false)
        try setKit("0.1.0")
        XCTAssertEqual(runs.refusal(project: project.path), CrewRuns.kitOldNotice)
    }

    /// The voice and the notch read these aloud, so none holds a command, a code mark or a quote.
    func testTheNoticesThatAreReadAloudHoldNoCommand() {
        for text in [CrewRuns.notPinnedNotice, CrewRuns.allStoppedNotice] {
            for bad in ["`", "'", "<", ">", "--", "config set", "resume ", "cd "] {
                XCTAssertFalse(text.contains(bad), "\(text) holds \(bad)")
            }
            XCTAssertTrue(text.contains("Coding tab"), text)
        }
        XCTAssertFalse(CrewRuns.allStoppedNotice.contains("Resume first"), "it offers no in-app Resume")
    }

    // MARK: The kit floor

    /// Replace the shim, as a kit of that version (or one that names none) would write it.
    private func setKit(_ version: String?) throws {
        let shim = crewHome.appendingPathComponent("bin/crew")
        try (version.map { CrewTestFiles.shim(version: $0) } ?? "#!/bin/sh\n").write(to: shim, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.path)
    }

    func testTheKitVersionIsReadFromTheShimWithNoProcess() throws {
        let shim = crewHome.appendingPathComponent("bin/crew")
        try setKit("0.2.0")
        XCTAssertEqual(CrewRuns.kitVersion(shim: shim), "0.2.0", "the form of the default CREW_HOME")
        try "#!/bin/sh\nexec \"/usr/bin/python3\" -I \"/tmp/a kit/crewhome/kit/0.10.1/bin/crew\" \"$@\"\n"
            .write(to: shim, atomically: true, encoding: .utf8)
        XCTAssertEqual(CrewRuns.kitVersion(shim: shim), "0.10.1", "the absolute path of another CREW_HOME")
        try "#!/bin/sh\necho hi\n".write(to: shim, atomically: true, encoding: .utf8)
        XCTAssertNil(CrewRuns.kitVersion(shim: shim))
        XCTAssertNil(CrewRuns.kitVersion(shim: crewHome.appendingPathComponent("bin/missing")))
    }

    func testTheFloorComparesVersionsAsNumbers() {
        XCTAssertEqual(CrewRuns.minKit, "0.2.0")
        for old in [nil, "0.1.0", "0.1.9", "0.0.9"] { XCTAssertFalse(CrewRuns.kitIsCurrent(old), "\(old ?? "nil")") }
        for fine in ["0.2.0", "0.2.1", "0.10.0", "1.0.0"] { XCTAssertTrue(CrewRuns.kitIsCurrent(fine), fine) }
    }

    /// The floor sits in the one check every start passes, so each way in is refused on a kit below it, and
    /// none is refused at it. A refused Approve keeps the plan, the card and the run that never started.
    func testTheKitFloorRefusesEveryWayToStart() async throws {
        let calls = Calls()
        let runs = makeRuns(["Plan ready.\n{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}", "Done."], calls: calls)
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        guard case .choice(let choice)? = runs.ask else { return XCTFail("no card") }
        var shown: [String] = []
        runs.onNotice = { _, text, _ in shown.append(text) }

        for old in [nil, "0.1.0"] {
            try setKit(old)
            let notice = CrewRuns.kitOldNotice
            XCTAssertEqual(runs.approvePending(), notice, "approvePending, \(old ?? "no version")")
            XCTAssertEqual(runs.approveExisting(taskID: "t-9", project: project.path, goal: "Plan"), notice)
            XCTAssertEqual(runs.refusal(project: project.path), notice)
            XCTAssertEqual(runs.startRefusal(project: project.path), CrewRuns.planWaits,
                           "a plan that waits is named first, and it stays refused")
            XCTAssertEqual(runs.pending?.taskID, "t-9", "a refused Approve keeps the plan")
            XCTAssertNotNil(runs.card)
            shown = []
            runs.answer(choice, selected: [CrewRuns.approve])
            XCTAssertEqual(shown, [notice], "answer: the notch says why")
            XCTAssertEqual(runs.pending?.taskID, "t-9")
            XCTAssertNil(runs.running)
        }
        runs.forgetPending()
        try setKit("0.1.0")
        XCTAssertEqual(runs.start("Task", project: project.path), CrewRuns.kitOldNotice)
        XCTAssertEqual(runs.startRefusal(), CrewRuns.kitOldNotice, "the voice hand-off")
        XCTAssertEqual(runs.approveExisting(taskID: "t-8", project: project.path, goal: "Other"), CrewRuns.kitOldNotice)
        XCTAssertNil(runs.running)
        var seen = await calls.seen
        XCTAssertEqual(seen.count, 1, "no run started on an old kit")

        // The text is read aloud by the voice hand-off and the notch, so it holds no command.
        for word in ["python", "crew install", "crew run", "$", "/"] {
            XCTAssertFalse(CrewRuns.kitOldNotice.contains(word), word)
        }

        for fine in ["0.2.0", "0.10.0"] {
            try setKit(fine)
            XCTAssertNil(runs.startRefusal(project: project.path), fine)
        }
        try setKit(CrewRuns.minKit)
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        seen = await calls.seen
        XCTAssertEqual(seen.count, 2)
    }

    func testAPlanIsApprovedAgainWhenTheKitIsNewEnough() async throws {
        let calls = Calls()
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}", "Done."], calls: calls)
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        try setKit("0.1.0")
        XCTAssertEqual(runs.approvePending(), CrewRuns.kitOldNotice)
        try setKit(CrewRuns.minKit)
        XCTAssertNil(runs.approvePending())
        await runs.job?.value
        let seen = await calls.seen
        XCTAssertEqual(Array(seen[1].arguments.suffix(3)), ["--task-id", "t-9", "--approved"])
    }

    /// The reserve of the run that this app just ended may still be open: the console says so with
    /// `settling`, and it is not a run from a terminal.
    func testTheRunThisAppJustEndedIsNotATerminalRun() async throws {
        let runs = makeRuns(["Done."], calls: Calls())
        try appendRow("reserve", task: "t-1", run: "r-1")
        XCTAssertEqual(runs.refusal(project: project.path), CrewRuns.terminalRunNotice)
        runs.settling = { true }
        XCTAssertNil(runs.refusal(project: project.path))
    }

    /// The voice hand-off asks with no project: the console names it.
    func testTheVoiceHandOffAsksAboutTheConsolesProject() throws {
        let runs = makeRuns([], calls: Calls())
        XCTAssertNil(runs.startRefusal(), "no project known: only the global STOP can refuse")
        runs.currentProject = { self.project.path }
        try setStop(project: true)
        XCTAssertEqual(runs.startRefusal(), CrewRuns.projectStoppedNotice)
        try setStop(global: true, project: false)
        XCTAssertEqual(runs.startRefusal(), CrewRuns.allStoppedNotice)
    }

    // MARK: The ledger, read at the click

    /// No console, no poll: the plan was approved in a terminal, as the lead's text says to do. The click
    /// reads the ledger, drops the plan and its card, and does not run the finished task again.
    func testApproveAtTheClickDropsAPlanThatATerminalApproved() async throws {
        let calls = Calls()
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}", "Done."], calls: calls)
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        guard case .choice(let choice)? = runs.ask else { return XCTFail("no card") }
        try appendRow("run", task: "t-9", run: "r-1", result: "needs_approval", at: Date().addingTimeInterval(-600))
        var shown: [String] = []
        runs.onNotice = { _, text, _ in shown.append(text) }

        runs.answer(choice, selected: [CrewRuns.approve])  // the plan still waits in the ledger
        await runs.job?.value
        var seen = await calls.seen
        XCTAssertEqual(seen.count, 2, "a plan that still waits is approved")
        shown.removeAll()

        // The same again, but the terminal approves it before the click.
        let again = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-10\"}"], calls: calls)
        XCTAssertNil(again.start("Other", project: project.path))
        await again.job?.value
        guard case .choice(let second)? = again.ask else { return XCTFail("no card") }
        try appendRow("run", task: "t-10", run: "r-2", result: "needs_approval", at: Date().addingTimeInterval(-300))
        try appendRow("reserve", task: "t-10", run: "r-3", at: Date().addingTimeInterval(-200), pid: getpid())
        try appendRow("run", task: "t-10", run: "r-3", result: "changed", at: Date().addingTimeInterval(-100))
        again.onNotice = { _, text, _ in shown.append(text) }
        again.answer(second, selected: [CrewRuns.approve])
        XCTAssertEqual(shown, [CrewRuns.planGone])
        XCTAssertNil(again.pending)
        XCTAssertNil(again.card)
        XCTAssertNil(again.ask)
        XCTAssertNil(again.running)
        seen = await calls.seen
        XCTAssertEqual(seen.count, 3, "the finished task did not run again")
    }

    /// The terminal's run still works when the click comes: the plan is just as gone, and nothing starts.
    func testApproveAtTheClickDropsAPlanWhoseTerminalRunStillWorks() async throws {
        let calls = Calls()
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}"], calls: calls)
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        try appendRow("run", task: "t-9", run: "r-1", result: "needs_approval", at: Date().addingTimeInterval(-300))
        try appendRow("reserve", task: "t-9", run: "r-2", pid: getpid())
        XCTAssertEqual(runs.approvePending(), CrewRuns.planGone)
        XCTAssertNil(runs.pending)
        XCTAssertNil(runs.card)
        let seen = await calls.seen
        XCTAssertEqual(seen.count, 1)
    }

    /// A plan that was finished elsewhere is no plan that waits: the voice hand-off is not refused for it.
    func testAStalePlanDoesNotRefuseTheVoiceHandOff() async throws {
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}", "Done."], calls: Calls())
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        XCTAssertEqual(runs.startRefusal(), CrewRuns.planWaits, "the ledger does not list it yet: it waits")
        try appendRow("run", task: "t-9", run: "r-1", result: "needs_approval", at: Date().addingTimeInterval(-300))
        XCTAssertEqual(runs.startRefusal(), CrewRuns.planWaits, "the ledger lists it as waiting")
        try appendRow("reserve", task: "t-9", run: "r-2", at: Date().addingTimeInterval(-200))
        try appendRow("run", task: "t-9", run: "r-2", result: "changed", at: Date().addingTimeInterval(-100))
        XCTAssertNil(runs.startRefusal())
        XCTAssertNil(runs.pending)
        XCTAssertNil(runs.card)
        XCTAssertNil(runs.start("Next", project: project.path))
        await runs.job?.value
    }

    func testAnotherPlanIsNotApprovedWhileThisAppHoldsOne() async throws {
        let calls = Calls()
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-1\"}"], calls: calls)
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        XCTAssertEqual(runs.approveExisting(taskID: "t-other", project: project.path, goal: "Other"),
                       CrewRuns.planWaits)
        XCTAssertEqual(runs.pending?.taskID, "t-1")
        let seen = await calls.seen
        XCTAssertEqual(seen.count, 1)
    }

    // MARK: The ledger and the plan this app holds

    private func waitingTask(_ id: String, state: CrewTask.State = .waiting, needsYou: Bool = true) -> CrewTask {
        CrewTask(id: id, project: project.path, title: id, state: state, at: Date(), costUSD: 0, runCount: 1,
                 needsYou: needsYou)
    }

    func testAPlanThatTheLedgerShowsFinishedIsDropped() async throws {
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}"], calls: Calls())
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        XCTAssertNotNil(runs.ask)

        runs.reconcile([waitingTask("t-9")], project: project.path)
        XCTAssertNotNil(runs.pending, "the ledger still shows the plan waiting")
        runs.reconcile([waitingTask("t-other", state: .changed, needsYou: false)], project: project.path)
        XCTAssertNotNil(runs.pending, "another task says nothing about this one, and a row not read yet is no news")
        runs.reconcile([waitingTask("t-9", state: .changed, needsYou: false)], project: "/another/project")
        XCTAssertNotNil(runs.pending, "a read of another project says nothing about this one")

        runs.reconcile([waitingTask("t-9", state: .changed, needsYou: false)], project: project.path)
        XCTAssertNil(runs.pending)
        XCTAssertNil(runs.card)
        XCTAssertNil(runs.ask)
        XCTAssertEqual(runs.approvePending(), CrewRuns.planGone, "Approve can no longer run it again")
    }

    func testAPlanThatWasResumedOrSetAsideIsDropped() async throws {
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}"], calls: Calls())
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        // A terminal approved it and its run works now: still "waiting" in the last row, but no longer open.
        runs.reconcile([waitingTask("t-9", state: .waiting, needsYou: false)], project: project.path)
        XCTAssertNil(runs.pending)
        XCTAssertNil(runs.card)
    }

    func testForgetPendingDropsThePlanAndItsCard() async throws {
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}"], calls: Calls())
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        runs.forgetPending()
        XCTAssertNil(runs.pending)
        XCTAssertNil(runs.card)
        XCTAssertNil(runs.ask)
    }

    // MARK: The task id from the lead

    func testATaskIdFromTheLeadMustBeOneThatTheKitWouldMake() {
        func id(_ value: String) -> String? {
            let line = "{\"crew_result\": \"needs_approval\", \"task_id\": \(String(decoding: try! JSONEncoder().encode(value), as: UTF8.self))}"
            return CrewResult(output: line).taskID
        }
        XCTAssertEqual(id("t-20261203-1000-abcd"), "t-20261203-1000-abcd")
        XCTAssertEqual(id("fix.hero_2"), "fix.hero_2")
        XCTAssertNil(id("../../../other"))
        XCTAssertNil(id("a/b"))
        XCTAssertNil(id("-x"), "a leading dash would read as a flag")
        XCTAssertNil(id("_x"))
        XCTAssertNil(id(""))
        XCTAssertNil(id("t-1\n"), "a trailing line break is not a name")
        XCTAssertNil(id(String(repeating: "a", count: 65)))
        XCTAssertEqual(id(String(repeating: "a", count: 64))?.count, 64)
        XCTAssertEqual(CrewResult(output: "{\"crew_result\": \"needs_approval\"}").word, "needs_approval")
    }

    func testAnUnsafeIdFromTheLeadIsNoIdAndAContinuedRunKeepsItsOwn() async throws {
        let runs = makeRuns([
            "Plan.\n{\"crew_result\": \"needs_approval\", \"task_id\": \"../../x\"}",
            "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-1\"}",
            "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-other\"}",
        ], calls: Calls())
        var shown: [String] = []
        runs.onResult = { _, text, _, _ in shown.append(text) }
        XCTAssertNil(runs.start("One", project: project.path))
        await runs.job?.value
        XCTAssertNil(runs.pending, "a plan with no usable id cannot wait")
        XCTAssertNil(runs.lastTaskID)
        XCTAssertEqual(shown, ["Plan."])

        XCTAssertNil(runs.start("Two", project: project.path))
        await runs.job?.value
        XCTAssertEqual(runs.pending?.taskID, "t-1")
        XCTAssertNil(runs.approvePending())
        await runs.job?.value
        XCTAssertEqual(runs.pending?.taskID, "t-1", "the id the app gave the run wins over the lead's own line")
    }

    // MARK: A child that leaves a helper behind

    func testTheStderrWaitIsBoundedWhenAHelperKeepsThePipeOpen() async throws {
        let begun = Date()
        // The shell exits at once. Its background `sleep` still holds stderr, so the pipe never ends.
        let output = await CrewRuns.runProcess(
            ["/bin/sh", "-c", "echo out; echo err >&2; sleep 20 >&2 &"], "/tmp", [:], child: RunChild(),
            stderrGrace: 0.3)
        XCTAssertLessThan(Date().timeIntervalSince(begun), 10, "the run ended, it did not wait for the helper")
        XCTAssertEqual(output.status, 0)
        XCTAssertEqual(output.stdout, "out\n")
        XCTAssertEqual(output.stderr, "err\n", "what arrived before the deadline is kept")
    }

    func testNotNowDropsTheTaskAndSkipKeepsIt() async throws {
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-3\"}"], calls: Calls())
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        guard case .choice(let choice)? = runs.ask else { return XCTFail("no card") }

        runs.answer(choice, selected: [])
        XCTAssertNil(runs.ask)
        XCTAssertNotNil(runs.pending, "Skip keeps the task waiting")
        runs.showLast()
        XCTAssertEqual(runs.ask, .choice(choice), "a click on a face shows the card again")

        runs.answer(choice, selected: [CrewRuns.notNow])
        XCTAssertNil(runs.ask)
        XCTAssertNil(runs.pending)
    }

    func testOneRunAtATime() async throws {
        let runs = makeRuns(["{\"crew_result\": \"no_change\", \"task_id\": \"t-4\"}"], calls: Calls())
        XCTAssertNil(runs.start("First", project: project.path))
        XCTAssertEqual(runs.start("Second", project: project.path), CrewRuns.busy)
        await runs.job?.value
        XCTAssertNil(runs.running)
    }

    func testNoTextShowsTheCrewLine() {
        let line = CrewRuns.failureLine(.init(status: 4, stdout: "", stderr: "crew: STOP file is set\n"))
        XCTAssertEqual(line, "The Crew stopped: STOP file is set")
    }

    func testNoShimNoRun() {
        let runs = CrewRuns(crewHome: crewHome.appendingPathComponent("missing"), home: crewHome) { _, _, _ in
            XCTFail("must not launch")
            return .init(status: 0, stdout: "", stderr: "")
        }
        XCTAssertEqual(runs.start("Task", project: project.path), CrewRuns.notInstalled)
    }

    // MARK: Depth

    func testQuickAddsItsFlagsAfterQuietAndDeepAddsEffort() {
        XCTAssertEqual(CrewRuns.arguments(shim: "/c", taskFile: "/f", taskID: nil, depth: .quick),
                       ["/c", "run", "--quiet", "--model", "sonnet", "--effort", "low", "--max-usd", "1.0",
                        "--file", "/f"])
        XCTAssertEqual(CrewRuns.arguments(shim: "/c", taskFile: "/f", taskID: nil, depth: .deep),
                       ["/c", "run", "--quiet", "--effort", "xhigh", "--file", "/f"])
        XCTAssertEqual(CrewRuns.arguments(shim: "/c", taskFile: "/f", taskID: nil, depth: .standard),
                       CrewRuns.arguments(shim: "/c", taskFile: "/f", taskID: nil),
                       "Standard is the argv of before")
    }

    func testAContinuedRunKeepsTheModelAndEffortAndDropsTheCap() {
        XCTAssertEqual(CrewRuns.arguments(shim: "/c", taskFile: "/f", taskID: "t-1", depth: .quick),
                       ["/c", "run", "--quiet", "--model", "sonnet", "--effort", "low", "--file", "/f",
                        "--task-id", "t-1", "--approved"])
        XCTAssertEqual(CrewRuns.arguments(shim: "/c", taskFile: "/f", taskID: "t-1", depth: .deep),
                       ["/c", "run", "--quiet", "--effort", "xhigh", "--file", "/f", "--task-id", "t-1", "--approved"])
    }

    func testARunStartsWithTheDepthItHasThen() async throws {
        let calls = Calls()
        let runs = makeRuns(["{\"crew_result\": \"changed\", \"task_id\": \"t-1\"}"], calls: calls)
        runs.depth = .quick
        XCTAssertNil(runs.start("Task", project: project.path))
        runs.depth = .deep
        await runs.job?.value
        let seen = await calls.seen
        let arguments = Array(seen[0].arguments.dropFirst(2).prefix(7))
        XCTAssertEqual(arguments, ["--quiet", "--model", "sonnet", "--effort", "low", "--max-usd", "1.0"])
    }

    // MARK: Cancel

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        @discardableResult func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    }

    func testCancelSignalsTheChildClearsTheRunAndReportsNothing() async throws {
        let (stream, gate) = AsyncStream<Void>.makeStream()
        let signals = Counter()
        let runs = CrewRuns(crewHome: crewHome, home: crewHome, launch: { _, _, _ in
            for await _ in stream { break }
            return CrewRuns.Output(status: 130, stdout: "", stderr: "crew: stopped\n")
        }, cancel: { signals.next(); gate.yield() })
        var shown: [String] = []
        runs.onResult = { _, text, _, _ in shown.append(text) }
        runs.cancel()
        XCTAssertEqual(signals.count, 0, "nothing to stop")

        XCTAssertNil(runs.start("Task", project: project.path))
        XCTAssertNotNil(runs.running)
        runs.cancel()
        XCTAssertEqual(signals.count, 1)
        XCTAssertNil(runs.running)
        XCTAssertNil(runs.runningSince)
        XCTAssertEqual(runs.lastResult, CrewRuns.stopped)
        XCTAssertEqual(runs.lastResult, "Stopped")
        await runs.job?.value
        XCTAssertTrue(shown.isEmpty, "a stopped run says and speaks nothing")
        XCTAssertEqual(runs.lastResult, "Stopped")
    }

    func testTheOldRunDoesNotHideTheNextOne() async throws {
        let (stream, gate) = AsyncStream<Void>.makeStream()
        let runs = CrewRuns(crewHome: crewHome, home: crewHome, launch: { arguments, _, _ in
            let file = arguments[arguments.firstIndex(of: "--file")! + 1]
            if (try? String(contentsOfFile: file, encoding: .utf8)) == "Old" {
                for await _ in stream { break }
                return CrewRuns.Output(status: 130, stdout: "Old.\n{\"crew_result\": \"no_change\", \"task_id\": \"t-old\"}", stderr: "")
            }
            return CrewRuns.Output(status: 0, stdout: "New.\n{\"crew_result\": \"changed\", \"task_id\": \"t-new\"}", stderr: "")
        }, cancel: { gate.yield() })
        var shown: [String] = []
        runs.onResult = { _, text, _, _ in shown.append(text) }
        XCTAssertNil(runs.start("Old", project: project.path))
        let first = runs.job
        runs.cancel()
        XCTAssertNil(runs.start("New", project: project.path), "a cancelled run no longer blocks")
        await first?.value
        await runs.job?.value
        XCTAssertEqual(shown, ["New."])
        XCTAssertEqual(runs.lastTaskID, "t-new")
        XCTAssertNil(runs.running)
    }

    /// A shim that stands in for `crew run`: "Old" stops one second after a SIGINT, "Slow" at once, any
    /// other task answers.
    private func writeShim() throws {
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let shim = crewHome.appendingPathComponent("bin/crew")
        try """
        #!/bin/sh
        # kit/\(CrewRuns.minKit)/bin/crew: the version that the app's floor reads
        while [ $# -gt 0 ]; do [ "$1" = "--file" ] && file="$2"; shift; done
        case "$(cat "$file")" in
          Old) sleep 20 & pid=$!; trap 'kill $pid; sleep 1; echo Old.; exit 130' INT; wait $pid ;;
          Slow) sleep 20 & pid=$!; trap 'kill $pid; exit 130' INT; wait $pid ;;
          *) sleep 0.3; echo New.; echo '{"crew_result": "changed", "task_id": "t-new"}' ;;
        esac

        """.write(to: shim, atomically: true, encoding: .utf8)
    }

    /// One handle for each run: the SIGINT that stopped a run must not meet the next run at its start.
    func testACancelledRunThatIsStillStoppingDoesNotStopTheNextRun() async throws {
        try writeShim()
        let runs = CrewRuns(crewHome: crewHome, home: crewHome)
        XCTAssertNil(runs.start("Old", project: project.path))
        try await Task.sleep(for: .milliseconds(400))
        let first = runs.job
        runs.cancel()
        XCTAssertNil(runs.start("New", project: project.path))
        await runs.job?.value
        XCTAssertEqual(runs.lastResult, "New.", "the new run ran to its end")
        XCTAssertEqual(runs.lastTaskID, "t-new")
        await first?.value
    }

    /// ...and the end of the old run must not take the handle of the next one away.
    func testTheEndOfACancelledRunDoesNotMakeTheNextRunUnstoppable() async throws {
        try writeShim()
        let runs = CrewRuns(crewHome: crewHome, home: crewHome)
        XCTAssertNil(runs.start("Old", project: project.path))
        try await Task.sleep(for: .milliseconds(400))
        let first = runs.job
        runs.cancel()
        XCTAssertNil(runs.start("Slow", project: project.path))
        let second = runs.job
        await first?.value  // the old run ends, about a second after its signal
        try await Task.sleep(for: .milliseconds(300))
        let begun = Date()
        runs.cancel()
        await second?.value
        XCTAssertLessThan(Date().timeIntervalSince(begun), 8, "the run was stopped, it did not wait for its 20 s")
    }

    func testARunThatEndsOrIsStoppedTellsTheConsole() async throws {
        var ends = 0
        let runs = CrewRuns(crewHome: crewHome, home: crewHome, launch: { _, _, _ in
            CrewRuns.Output(status: 0, stdout: "Done.", stderr: "")
        }, cancel: {})
        runs.onEnd = { ends += 1 }
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        XCTAssertEqual(ends, 1)
        runs.cancel()
        XCTAssertEqual(ends, 1, "nothing was running")
        XCTAssertNil(runs.start("Task", project: project.path))
        runs.cancel()
        XCTAssertEqual(ends, 2)
        await runs.job?.value
        XCTAssertEqual(ends, 2, "a stopped run reports its end once")
    }

    func testASignalReachesARealChildBeforeAndAfterItStarts() async throws {
        let child = RunChild()
        let begun = Date()
        async let output = CrewRuns.runProcess(["/bin/sleep", "20"], "/tmp", [:], child: child)
        try await Task.sleep(for: .milliseconds(300))
        child.interrupt()
        let result = await output
        XCTAssertLessThan(Date().timeIntervalSince(begun), 10, "the child did not wait for its 20 s")
        XCTAssertEqual(result.status, SIGINT)

        // A signal that comes first is kept for the child that follows.
        let early = RunChild()
        early.interrupt()
        let again = Date()
        _ = await CrewRuns.runProcess(["/bin/sleep", "20"], "/tmp", [:], child: early)
        XCTAssertLessThan(Date().timeIntervalSince(again), 10)
    }

    // MARK: Approve a task from a terminal

    func testApproveExistingContinuesATaskThisAppDidNotStart() async throws {
        let calls = Calls()
        let runs = makeRuns(["Done.\n{\"crew_result\": \"changed\", \"task_id\": \"t-7\"}"], calls: calls)
        XCTAssertEqual(runs.approveExisting(taskID: "t-7", project: project.path, goal: "  "), "The task is empty.")
        XCTAssertNil(runs.approveExisting(taskID: "t-7", project: project.path, goal: "Cut the latency.",
                                          answer: "Warm on launch"))
        XCTAssertEqual(runs.approveExisting(taskID: "t-8", project: project.path, goal: "Other"), CrewRuns.busy)
        await runs.job?.value
        let seen = await calls.seen
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(Array(seen[0].arguments.suffix(3)), ["--task-id", "t-7", "--approved"])
        XCTAssertEqual(seen[0].folder, project.path)
        XCTAssertTrue(seen[0].task.hasPrefix("Cut the latency."))
        XCTAssertTrue(seen[0].task.contains("approved"))
        XCTAssertTrue(seen[0].task.contains("The owner's answer to the open question: Warm on launch"))
        XCTAssertEqual(runs.lastTaskID, "t-7")
        XCTAssertEqual(runs.lastResult, "Done.")
    }

    /// The plan that this app holds and its card would be dropped by an approval of another plan.
    func testApproveExistingRefusesAnotherPlanWhileThisAppHoldsOne() async throws {
        let calls = Calls()
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-1\"}"], calls: calls)
        XCTAssertNil(runs.start("Task", project: project.path))
        await runs.job?.value
        XCTAssertEqual(runs.pending?.taskID, "t-1")
        XCTAssertEqual(runs.approveExisting(taskID: "t-2", project: project.path, goal: "Other"), CrewRuns.planWaits)
        XCTAssertEqual(runs.pending?.taskID, "t-1", "the held plan stays")
        XCTAssertNotNil(runs.ask, "and so does its card")
        let seen = await calls.seen
        XCTAssertEqual(seen.count, 1, "nothing started")
    }

    func testApproveExistingNeedsTheKit() {
        let runs = CrewRuns(crewHome: crewHome.appendingPathComponent("missing"), home: crewHome) { _, _, _ in
            XCTFail("must not launch")
            return .init(status: 0, stdout: "", stderr: "")
        }
        XCTAssertEqual(runs.approveExisting(taskID: "t-1", project: project.path, goal: "Goal"), CrewRuns.notInstalled)
    }

    func testTheTaskOfTheLastResultIsKeptAndAPlanLeavesItAlone() async throws {
        let runs = makeRuns([
            "{\"crew_result\": \"changed\", \"task_id\": \"t-1\"}",
            "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-2\"}",
            "no result line",
        ], calls: Calls())
        XCTAssertNil(runs.start("One", project: project.path))
        await runs.job?.value
        XCTAssertEqual(runs.lastTaskID, "t-1")
        XCTAssertNil(runs.start("Two", project: project.path))
        await runs.job?.value
        XCTAssertEqual(runs.lastTaskID, "t-1", "a plan is not a result")
        XCTAssertEqual(runs.pending?.taskID, "t-2")
        runs.answer(try XCTUnwrap(choice(runs)), selected: [CrewRuns.notNow])
        XCTAssertNil(runs.start("Three", project: project.path))
        await runs.job?.value
        XCTAssertNil(runs.lastTaskID, "a run with no task has none")
    }

    private func choice(_ runs: CrewRuns) -> AgentChoice? {
        if case .choice(let choice)? = runs.card { return choice }
        return nil
    }

    func testSeedForSnapshotShowsARunningTask() {
        let runs = CrewRuns(crewHome: crewHome, home: crewHome)
        runs.seedForSnapshot(running: CrewRuns.Run(task: "Fix it", project: project.path, taskID: nil))
        XCTAssertEqual(runs.running?.task, "Fix it")
        XCTAssertNotNil(runs.runningSince)
    }

    // MARK: The hand-off

    /// A plan waits: the person is told before the card, and nothing starts even if the card is answered.
    func testTheVoiceHandOffIsRefusedWhileAPlanWaits() async throws {
        let calls = Calls()
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-6\"}"], calls: calls)
        XCTAssertNil(runs.start("First", project: project.path))
        await runs.job?.value
        var cards = 0
        let runner = DelegateToolRunner(
            environment: DelegateToolRunner.Environment(
                tools: [DelegateToolCatalog.delegateTask], deskFolder: project.path,
                destination: CrewRuns.destination(project: project.path),
                handOff: { task, folder in runs.start(task, project: folder) },
                refusal: { runs.startRefusal() }),
            requestApproval: { _ in cards += 1; return .allowedOnce })

        let (result, handOff) = await runner.run(ToolCall(tool: "delegate_task", arguments: ["task": "no, stop"]))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.text, CrewRuns.planWaits)
        XCTAssertNil(handOff)
        XCTAssertEqual(cards, 0, "no card asks for what cannot run")

        // The plan appears while the card is up: the start refuses it too.
        let late = DelegateToolRunner(
            environment: DelegateToolRunner.Environment(
                tools: [DelegateToolCatalog.delegateTask], deskFolder: project.path,
                handOff: { task, folder in runs.start(task, project: folder) }),
            requestApproval: { _ in .allowedOnce })
        let (lateResult, _) = await late.run(ToolCall(tool: "delegate_task", arguments: ["task": "no, stop"]))
        XCTAssertFalse(lateResult.ok)
        XCTAssertEqual(lateResult.text, CrewRuns.planWaits)
        let seen = await calls.seen
        XCTAssertEqual(seen.count, 1, "nothing was started and nothing was approved")
        XCTAssertEqual(runs.pending?.taskID, "t-6")
    }

    func testDelegateIsOfferedForTheCrewWithItsConsent() {
        let offered = { (consented: Bool, local: Bool) in
            DelegateToolCatalog.offered(kunai: false, shed: false, deskFolder: nil, consented: false,
                                        staysLocal: local, crewProject: "/p", crewConsented: consented)
                .map(\.name)
        }
        XCTAssertEqual(offered(true, false), ["delegate_task"])
        XCTAssertEqual(offered(false, false), [])
        XCTAssertEqual(offered(true, true), [], "a capture kept on this Mac never goes to the Crew")
    }

    // MARK: Spoken, and where a result goes

    private final class Seen: @unchecked Sendable {
        var results: [(text: String, spoken: Bool)] = []
        var notices: [String] = []
    }

    private func listen(_ runs: CrewRuns) -> Seen {
        let seen = Seen()
        runs.onResult = { _, text, _, spoken in seen.results.append((text, spoken)) }
        runs.onNotice = { _, text, _ in seen.notices.append(text) }
        return seen
    }

    func testASpokenFlagDefaultsToFalseAndAStartCanSetIt() async throws {
        XCTAssertFalse(CrewRuns.Run(task: "t", project: "/p").spoken)
        let runs = makeRuns(["Typed.", "Said."], calls: Calls())
        let seen = listen(runs)
        XCTAssertNil(runs.start("A typed task", project: project.path))
        XCTAssertEqual(runs.running?.spoken, false)
        await runs.job?.value
        XCTAssertNil(runs.start("A spoken task", project: project.path, spoken: true))
        XCTAssertEqual(runs.running?.spoken, true)
        await runs.job?.value
        XCTAssertEqual(seen.results.map(\.text), ["Typed.", "Said."])
        XCTAssertEqual(seen.results.map(\.spoken), [false, true])
        XCTAssertTrue(seen.notices.isEmpty, "a result is not a notice")
    }

    /// The plan question is the one hop where the flag was lost: a task that you said out loud and that stops
    /// at a plan must still answer aloud after Approve.
    func testASpokenTaskStillAnswersAloudAfterAPlanAndItsApprove() async throws {
        let runs = makeRuns([
            "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-5\"}",
            "Done.\n{\"crew_result\": \"changed\", \"task_id\": \"t-5\"}",
        ], calls: Calls())
        let seen = listen(runs)
        XCTAssertNil(runs.start("Say it", project: project.path, spoken: true))
        await runs.job?.value
        XCTAssertEqual(runs.pending?.spoken, true, "the waiting run keeps it")
        XCTAssertTrue(seen.results.isEmpty, "a plan is a question, not a result")
        XCTAssertNil(runs.approvePending())
        XCTAssertEqual(runs.running?.spoken, true)
        await runs.job?.value
        XCTAssertEqual(seen.results.map(\.text), ["Done."])
        XCTAssertEqual(seen.results.map(\.spoken), [true])
    }

    func testATypedPlanStaysTypedAfterApprove() async throws {
        let runs = makeRuns([
            "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-5\"}",
            "Done.\n{\"crew_result\": \"changed\", \"task_id\": \"t-5\"}",
        ], calls: Calls())
        let seen = listen(runs)
        XCTAssertNil(runs.start("Type it", project: project.path))
        await runs.job?.value
        XCTAssertEqual(runs.pending?.spoken, false)
        XCTAssertNil(runs.approvePending())
        await runs.job?.value
        XCTAssertEqual(seen.results.map(\.spoken), [false])
    }

    /// A terminal made the task, so Approve from here is not a spoken answer.
    func testApproveExistingIsNeverSpoken() async throws {
        let runs = makeRuns(["Done.\n{\"crew_result\": \"changed\", \"task_id\": \"t-7\"}"], calls: Calls())
        let seen = listen(runs)
        XCTAssertNil(runs.approveExisting(taskID: "t-7", project: project.path, goal: "Cut the latency."))
        XCTAssertEqual(runs.running?.spoken, false)
        await runs.job?.value
        XCTAssertEqual(seen.results.map(\.spoken), [false])
    }

    /// A refusal of a notch Approve and a click on a face are notices: they show and never speak. A refusal of a
    /// spoken start is the tool result of the voice hand-off, so it keeps its voice there and calls neither.
    func testARefusalAndAClickOnAFaceAreNotices() async throws {
        let calls = Calls()
        let runs = makeRuns(["{\"crew_result\": \"needs_approval\", \"task_id\": \"t-3\"}", "Done."], calls: calls)
        let seen = listen(runs)
        XCTAssertNil(runs.start("Task", project: project.path, spoken: true))
        await runs.job?.value
        guard case .choice(let choice)? = runs.ask else { return XCTFail("no card") }

        try setStop(global: true)
        runs.answer(choice, selected: [CrewRuns.approve])
        XCTAssertEqual(seen.notices, [CrewRuns.allStoppedNotice])
        XCTAssertTrue(seen.results.isEmpty, "a refusal of a spoken task's Approve does not speak")
        try setStop(global: false)
        runs.forgetPending()

        // A click on a face shows the last result as a notice.
        XCTAssertNil(runs.start("Again", project: project.path, spoken: true))
        await runs.job?.value
        XCTAssertEqual(seen.results.map(\.text), ["Done."], "the end of a run is a result")
        seen.results.removeAll()
        seen.notices.removeAll()
        runs.showLast()
        XCTAssertEqual(seen.notices, ["Done."])
        XCTAssertTrue(seen.results.isEmpty)

        // The refusal of a spoken start is the return value, with no closure called.
        try setStop(global: true)
        seen.notices.removeAll()
        XCTAssertEqual(runs.start("Say it", project: project.path, spoken: true), CrewRuns.allStoppedNotice)
        XCTAssertTrue(seen.notices.isEmpty)
        XCTAssertTrue(seen.results.isEmpty)
    }
}
