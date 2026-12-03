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
        try "#!/bin/sh\n".write(to: shim, atomically: true, encoding: .utf8)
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
        runs.onResult = { _, text, _ in shown.append(text) }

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

    func testASpokenTaskWhileWaitingIsTheAnswer() async throws {
        let calls = Calls()
        let runs = makeRuns([
            "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-2\"}",
            "{\"crew_result\": \"changed\", \"task_id\": \"t-2\"}",
        ], calls: calls)
        XCTAssertNil(runs.start("Pick a headline", project: project.path))
        await runs.job?.value
        XCTAssertNotNil(runs.ask)

        XCTAssertNil(runs.start("Use the second one", project: "/somewhere/else"))
        await runs.job?.value
        let seen = await calls.seen
        XCTAssertEqual(seen[1].folder, project.path, "the answer goes to the waiting task's project")
        XCTAssertTrue(seen[1].task.hasPrefix("Pick a headline"))
        XCTAssertTrue(seen[1].task.contains("The owner's answer to the open question: Use the second one"))
        XCTAssertTrue(seen[1].arguments.contains("--approved"))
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
        runs.onResult = { _, text, _ in shown.append(text) }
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
        runs.onResult = { _, text, _ in shown.append(text) }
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
}
