import XCTest

@testable import WhisperMaster

/// A stand-in for the `crew` shim: it answers the console's calls and keeps what it was asked.
private final class CLIStub: @unchecked Sendable {
    struct Call: Equatable {
        var args: [String]
        var person: Bool
        var folder: String
    }

    private let lock = NSLock()
    private var log: [Call] = []
    private var state = (level: "L2", configured: "L2", cap: 3.0)
    /// The kit predates `config` and the run flags.
    var oldKit = false
    /// A write answers 0 and changes nothing.
    var ignoreWrites = false
    var refuseCap: CrewCLI.Result?

    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return log }
    var writes: [Call] { calls.filter(\.person) }

    func setLevels(running: String, configured: String) {
        lock.lock(); defer { lock.unlock() }
        state.level = running
        state.configured = configured
    }

    func launch(_ argv: [String], _ folder: String, _: [String: String]) -> CrewCLI.Result {
        lock.lock(); defer { lock.unlock() }
        let args = Array(argv.drop { !$0.hasSuffix("/bin/crew") }.dropFirst())
        let person = argv.first == CrewCLI.script
        log.append(Call(args: args, person: person, folder: folder))
        switch (args.first ?? "", args.dropFirst().first ?? "") {
        case ("budget", _):
            return .init(status: 0, text: """
                {
                  "account": "shob",
                  "level": "\(state.level)",
                  "configured_level": "\(state.configured)",
                  "stop": {"project": false, "global": false},
                  "windows": {
                    "five_hour": {"used_pct": 38, "limit_pct": 90, "unknown": false, "age_s": 7200},
                    "seven_day": {"used_pct": 98, "limit_pct": 80, "unknown": true, "age_s": 512505}
                  },
                  "today": {"spent_usd": 1.24, "cap_usd": 25}
                }

                """)
        case ("config", "get"):
            if oldKit { return .init(status: 2, text: "crew: error: argument command: invalid choice: 'config'\n") }
            return .init(status: 0, text: "{\"v\":1,\"task_cap_usd\":{\"value\":\(state.cap),\"min\":1.05,\"max\":25.0},\"in_flight\":false}\n")
        case ("config", "set"):
            if let refuseCap { return refuseCap }
            guard person else { return .init(status: 2, text: "crew: crew config set needs a person at a terminal\n") }
            let old = state.cap
            let new = Double(args[3]) ?? 0
            if !ignoreWrites { state.cap = new }
            return .init(status: 0, text: "{\"ok\":true,\"key\":\"task_cap_usd\",\"old\":\(old),\"new\":\(new)}\r\n")
        case ("autonomy", _):
            guard person else { return .init(status: 2, text: "crew: crew autonomy needs a person at a terminal\n") }
            if !ignoreWrites { state.level = args[1]; state.configured = args[1] }
            return .init(status: 0, text: "crew: autonomy \(state.configured) -> \(args[1])\r\n")
        case ("run", _):
            if oldKit, args.contains("--model") || args.contains("--effort") {
                return .init(status: 2, text: "crew: error: unrecognized arguments: --model sonnet\n")
            }
            let quick = args.contains("--max-usd")
            let model = args.firstIndex(of: "--model").map { args[$0 + 1] } ?? "opus"
            let effort = args.firstIndex(of: "--effort").map { args[$0 + 1] } ?? "high"
            return .init(status: 0, text: """
                ["/u/.local/bin/claude", "-p", "--max-budget-usd", "\(quick ? "0.70" : "2.00")", "--model", "\(model)", "--effort", "\(effort)"]
                [crew] task_id=t-x run_id=r-x level=\(state.level) cap_usd=2.00 approved=false purpose=task
                [crew] Follow the lead protocol. End with the crew_result line.

                """)
        default:
            return .init(status: 1, text: "crew: unexpected \(args)\n")
        }
    }
}

/// A stand-in for `crew run`: what it was given, and what it answers.
private final class RunStub: @unchecked Sendable {
    struct Call {
        var arguments: [String]
        var folder: String
        var task: String
    }

    private let lock = NSLock()
    private var seen: [Call] = []
    private var outputs: [String] = []
    let gate: AsyncStream<Void>
    let release: AsyncStream<Void>.Continuation
    var holds = false
    var cancels = 0

    init() { (gate, release) = AsyncStream<Void>.makeStream() }

    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return seen }
    func answer(with outputs: String...) { lock.lock(); self.outputs = outputs; lock.unlock() }

    func launch(_ arguments: [String], _ folder: String) async -> CrewRuns.Output {
        let file = arguments[arguments.firstIndex(of: "--file")! + 1]
        let task = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""
        lock.lock()
        seen.append(Call(arguments: arguments, folder: folder, task: task))
        let hold = holds
        let text = outputs.isEmpty ? "" : outputs.removeFirst()
        lock.unlock()
        if hold { for await _ in gate { break } }
        return CrewRuns.Output(status: text.isEmpty ? 4 : 0, stdout: text,
                               stderr: text.isEmpty ? "crew: STOP file is set\n" : "")
    }

    func cancel() { lock.lock(); cancels += 1; lock.unlock(); release.yield() }
}

private final class Skew: @unchecked Sendable { var seconds = 0.0 }

@MainActor
final class CrewConsoleTests: XCTestCase {
    private var root: URL!
    private var crewHome: URL!
    private var home: URL!
    private var project: URL!
    private var suite = ""
    private var defaults: UserDefaults!
    private var cli: CLIStub!
    private var run: RunStub!
    private var crew: CrewAgents!
    private var runs: CrewRuns!
    private var console: CrewConsole!
    private let now = crewDate("2026-12-03T12:00:00.000Z")
    /// Seconds the console's clock is ahead of `now`.
    private let skew = Skew()
    private var ledger: URL { project.appendingPathComponent(".crew/ledger.jsonl") }

    override func setUpWithError() throws {
        root = try CrewTestFiles.makeFolder()
        crewHome = root.appendingPathComponent("crew-home")
        home = root.appendingPathComponent("home")
        project = root.appendingPathComponent("proj")
        let shim = crewHome.appendingPathComponent("bin/crew")
        let claude = home.appendingPathComponent(".local/bin/claude")
        for file in [shim, claude] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (file == shim ? CrewTestFiles.shim() : "#!/bin/sh\n").write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        try crewWriteRoster(project, agents: crewSampleAgents)
        suite = "crew-console-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        cli = CLIStub()
        run = RunStub()
        var prefs = CrewPrefs()
        prefs.project = project.path
        prefs.save(defaults)
    }

    override func tearDown() {
        console?.stop()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    /// The console reads what `setUp` saved. Call again after changing the prefs or the stubs.
    private func makeConsole(handOff: Bool = true) {
        crew = CrewAgents(crewHome: crewHome, defaults: defaults)
        let run = self.run!, cli = self.cli!
        runs = CrewRuns(crewHome: crewHome, home: home, launch: { arguments, folder, _ in
            await run.launch(arguments, folder)
        }, cancel: { run.cancel() })
        console = CrewConsole(
            agents: crew, runs: runs, history: CrewHistory(),
            cli: CrewCLI(shim: crewHome.appendingPathComponent("bin/crew"), home: home, launch: { argv, folder, env in
                cli.launch(argv, folder, env)
            }),
            defaults: defaults, home: home, now: { [now, skew] in now.addingTimeInterval(skew.seconds) }, summaryDelay: .zero)
        console.handOffAllowed = handOff
    }

    // MARK: Fixtures

    private func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self) + "\n"
    }

    private func ledgerRow(_ task: String, _ id: String, result: String, outcome: String = "ok",
                           at ts: String = "2026-12-03T11:00:00.000Z") -> String {
        json(["t": "run", "v": 1, "ts": ts, "run_id": id, "task_id": task, "purpose": "task", "agent": "lead",
              "model": "opus", "effort": "high", "cost_usd": 0.45, "duration_ms": 4000, "crew_result": result,
              "outcome": outcome, "exit_code": 0])
    }

    private func reserveRow(_ task: String, _ id: String, at ts: String) -> String {
        json(["t": "reserve", "v": 1, "ts": ts, "run_id": id, "task_id": task, "agent": "lead", "cap_usd": 2.0])
    }

    private func append(_ text: String) throws {
        try CrewTestFiles.append(text, to: ledger)
    }

    private func writePlan(_ task: String, goal: String = "Cut cold-start chord latency.") throws {
        let folder = project.appendingPathComponent(".crew/tasks/\(task)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "# Plan: Warm the model (\(task))\n\n## Goal\n\(goal)\n\n## Open question\nWarm on launch or on first key?\n\n## Steps\n1. Edit.\n"
            .write(to: folder.appendingPathComponent("plan.md"), atomically: true, encoding: .utf8)
    }

    private func tasks() -> [String] { console.tasks.map(\.id) }

    // MARK: Stage

    func testTheStageOrderIsSetupRunningExternalDecidingFinishedIdle() {
        let task = CrewTask(id: "t-1", project: "/p", title: "T", state: .changed, at: now, costUSD: 0, runCount: 1)
        let ready = [CrewSetupStep(kind: .claude, done: true), CrewSetupStep(kind: .handOff, done: true)]
        let missing = [CrewSetupStep(kind: .claude, done: true), CrewSetupStep(kind: .handOff, done: false)]
        func stage(_ setup: [CrewSetupStep], running: Bool = false, external: Bool = false,
                   deciding: CrewTask? = nil, finished: CrewTask? = nil) -> CrewStage {
            CrewConsole.stage(setup: setup, running: running, external: external, deciding: deciding, finished: finished)
        }
        XCTAssertEqual(stage(missing, running: true, external: true, deciding: task, finished: task), .setup(missing))
        XCTAssertEqual(stage(ready, running: true, external: true, deciding: task, finished: task), .running)
        XCTAssertEqual(stage(ready, external: true, deciding: task, finished: task), .external)
        XCTAssertEqual(stage(ready, deciding: task, finished: task), .deciding(task))
        XCTAssertEqual(stage(ready, finished: task), .finished(task))
        XCTAssertEqual(stage(ready), .idle)
    }

    func testSetupListsTheFourStepsAndLeavesWhenTheyAreDone() async throws {
        makeConsole(handOff: false)
        XCTAssertEqual(console.setup.map(\.kind), [.claude, .kit, .project, .handOff])
        XCTAssertEqual(console.setup.map(\.done), [true, true, true, false])
        XCTAssertEqual(console.setup[2].detail, "proj")
        guard case .setup = console.stage else { return XCTFail("\(console.stage)") }
        console.handOffAllowed = true
        XCTAssertEqual(console.stage, .idle)

        try FileManager.default.removeItem(at: crewHome.appendingPathComponent("bin/crew"))
        await console.tick()
        XCTAssertEqual(console.setup.map(\.done), [true, false, true, true], "the poll sees a kit that left")
        guard case .setup = console.stage else { return XCTFail("\(console.stage)") }
    }

    /// A kit below the floor is a kit that is there and not done: the Stage asks to reinstall, and the poll
    /// sees the new kit when it arrives.
    func testAKitBelowTheFloorIsASetupStepThatIsNotDone() async throws {
        makeConsole()
        XCTAssertEqual(console.stage, .idle)
        XCTAssertEqual(console.probe, CrewConsole.Probe(claude: true, kit: console.probe.kit, kitVersion: CrewRuns.minKit))
        let shim = crewHome.appendingPathComponent("bin/crew")
        try CrewTestFiles.shim(version: "0.1.0").write(to: shim, atomically: true, encoding: .utf8)
        await console.tick()
        XCTAssertEqual(console.probe.kitVersion, "0.1.0")
        XCTAssertEqual(console.setup.map(\.done), [true, false, true, true])
        XCTAssertNotNil(console.setup[1].detail, "the kit is found, so the row says old and not missing")
        guard case .setup = console.stage else { return XCTFail("\(console.stage)") }
        XCTAssertNotNil(runs.start("Task", project: project.path), "and a start is refused on it")

        try CrewTestFiles.shim().write(to: shim, atomically: true, encoding: .utf8)
        await console.tick()
        XCTAssertEqual(console.setup.map(\.done), [true, true, true, true])
        XCTAssertEqual(console.stage, .idle)
    }

    func testNoProjectIsASetupStep() {
        defaults.removePersistentDomain(forName: suite)
        makeConsole()
        XCTAssertNil(console.project)
        XCTAssertEqual(console.setup.map(\.done), [true, true, false, true])
    }

    func testARunStartedInATerminalLocksTheComposer() async throws {
        makeConsole()
        try append(reserveRow("t-term", "r-1", at: "2026-12-03T11:50:00.000Z"))
        await console.tick()
        XCTAssertEqual(console.stage, .external)
        console.send("Do something")
        XCTAssertEqual(console.notice, "A run from a terminal is working in this project.")
        XCTAssertTrue(run.calls.isEmpty, "nothing starts beside a run from a terminal")
        XCTAssertNil(runs.running)
    }

    /// The kit closes its reserve a moment after its process ends, and a stop is slower still: the run that
    /// this app just ended is not a run from a terminal.
    func testTheRunThisAppEndedIsNotATerminalRunWhileItsReserveIsOpen() async throws {
        makeConsole()
        run.holds = true
        run.answer(with: "Done.\n{\"crew_result\": \"changed\", \"task_id\": \"t-1\"}")
        console.send("Warm it")
        try append(reserveRow("t-1", "r-1", at: "2026-12-03T11:59:00.000Z"))
        await console.tick()
        XCTAssertEqual(console.stage, .running)
        run.release.yield()
        await runs.job?.value
        await console.job?.value
        XCTAssertTrue(console.inFlight, "the ledger shows the reserve still open")
        XCTAssertFalse(console.external)
        XCTAssertNotEqual(console.stage, .external)
        XCTAssertNil(console.lockReason)
        console.send("Next task")
        XCTAssertNil(console.notice, "not refused as a run from a terminal")
        run.release.yield()
        await runs.job?.value
        try append(ledgerRow("t-1", "r-1", result: "changed"))
        await console.tick()
        XCTAssertFalse(console.inFlight)
    }

    func testStopThisRunLeavesNoTerminalStageButARunThatLastsDoes() async throws {
        makeConsole()
        run.holds = true
        run.answer(with: "late")
        console.send("Task")
        try append(reserveRow("t-1", "r-1", at: "2026-12-03T11:59:00.000Z"))
        await console.tick()
        console.stopRun()
        await console.job?.value
        XCTAssertTrue(console.inFlight, "the kit has not written its stopped row yet")
        XCTAssertNotEqual(console.stage, .external)
        XCTAssertNil(console.lockReason)
        // The settle time is over and the reserve is still open: this is a run from a terminal.
        skew.seconds = CrewConsole.settleSeconds + 1
        await console.tick()
        XCTAssertEqual(console.stage, .external)
        XCTAssertNotNil(console.lockReason)
    }

    func testApproveRefusesAPlanFromATerminalWhileThisAppHoldsAnotherPlan() async throws {
        makeConsole()
        try writePlan("t-mine")
        try writePlan("t-term")
        run.answer(with: "Plan.\n{\"crew_result\": \"needs_approval\", \"task_id\": \"t-mine\"}")
        console.send("Mine")
        await runs.job?.value
        try append(ledgerRow("t-term", "r-1", result: "needs_approval", at: "2026-12-03T05:00:00.000Z"))
        await console.tick()
        console.selectedTaskID = "t-term"
        console.approve()
        XCTAssertEqual(console.notice, CrewRuns.planWaits)
        XCTAssertEqual(run.calls.count, 1, "nothing started")
        XCTAssertEqual(runs.pending?.taskID, "t-mine", "the app's own plan and its card stay")
        XCTAssertNotNil(runs.card)
    }

    /// The voice hand-off and the notch Approve call `CrewRuns` and never the console: both are refused by
    /// the same check that refuses Send.
    func testStopAndATerminalRunRefuseTheVoiceHandOffAndTheNotchApprove() async throws {
        makeConsole()
        try writePlan("t-9")
        run.answer(with: "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}",
                   "{\"crew_result\": \"changed\", \"task_id\": \"t-9\"}")
        console.send("Cut the latency")
        await runs.job?.value
        guard case .choice(let choice)? = runs.card else { return XCTFail("no card") }
        // runEnded starts a ledger read. Let it land before the terminal run opens its reserve, or a slow
        // read sees that reserve inside the settle window and the console never calls the run external.
        await console.job?.value

        try append(reserveRow("t-term", "r-9", at: "2026-12-03T11:50:00.000Z"))
        await console.tick()
        XCTAssertTrue(console.external)
        runs.answer(choice, selected: [CrewRuns.approve])
        XCTAssertEqual(runs.pending?.taskID, "t-9", "no second writer beside a run from a terminal")
        XCTAssertNotNil(runs.card)
        XCTAssertEqual(run.calls.count, 1)
        XCTAssertEqual(runs.startRefusal(), CrewRuns.planWaits)
        console.approve()
        XCTAssertEqual(console.notice, CrewRuns.terminalRunNotice)
        XCTAssertEqual(run.calls.count, 1)

        // The terminal run ends and STOP is set: the console, the notch and the voice are all refused.
        try append(ledgerRow("t-term", "r-9", result: "changed", at: "2026-12-03T11:55:00.000Z"))
        await console.tick()
        XCTAssertFalse(console.external)
        crew.stopAll()
        await crew.step()
        runs.answer(choice, selected: [CrewRuns.approve])
        XCTAssertEqual(runs.pending?.taskID, "t-9", "the waiting plan does not vanish under STOP")
        XCTAssertEqual(runs.approvePending(), CrewRuns.allStoppedNotice)
        console.approve()
        XCTAssertEqual(console.notice, CrewRuns.allStoppedNotice)
        XCTAssertEqual(run.calls.count, 1)

        console.resume()
        await crew.step()
        runs.answer(choice, selected: [CrewRuns.approve])
        await runs.job?.value
        XCTAssertEqual(run.calls.count, 2)
        XCTAssertEqual(Array(try XCTUnwrap(run.calls.last).arguments.suffix(3)), ["--task-id", "t-9", "--approved"])
    }

    // MARK: The Coding page is closed

    /// `start()` was never called, so nothing polls: `isStopped`, `inFlight` and the ledger are as old as the
    /// page. The voice hand-off and the notch Approve still read STOP and the ledger at the click.
    func testWithThePageClosedStopRefusesTheVoiceHandOffAndTheNotchApprove() async throws {
        makeConsole()
        try writePlan("t-9")
        run.answer(with: "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}",
                   "{\"crew_result\": \"changed\", \"task_id\": \"t-9\"}")
        let global = crewHome.appendingPathComponent("STOP")
        try "stopped 2026-12-03T11:00:00.000Z terminal\n".write(to: global, atomically: true, encoding: .utf8)
        XCTAssertFalse(console.isStopped, "no poll has seen it")
        XCTAssertEqual(runs.startRefusal(), CrewRuns.allStoppedNotice)
        XCTAssertEqual(runs.start("Cut the latency", project: project.path), CrewRuns.allStoppedNotice)
        XCTAssertTrue(run.calls.isEmpty)
        try FileManager.default.removeItem(at: global)

        XCTAssertNil(runs.start("Cut the latency", project: project.path))
        await runs.job?.value
        guard case .choice(let choice)? = runs.card else { return XCTFail("no card") }
        var shown: [String] = []
        runs.onNotice = { _, text, _ in shown.append(text) }
        try "stopped\n".write(to: global, atomically: true, encoding: .utf8)
        runs.answer(choice, selected: [CrewRuns.approve])
        XCTAssertEqual(shown, [CrewRuns.allStoppedNotice])
        XCTAssertEqual(runs.pending?.taskID, "t-9", "the plan stays under STOP")
        XCTAssertNotNil(runs.card)
        XCTAssertEqual(run.calls.count, 1)

        // The project's own STOP file stops it too, and the app's Resume does not remove that one.
        try FileManager.default.removeItem(at: global)
        let local = project.appendingPathComponent(".crew/STOP")
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "stopped\n".write(to: local, atomically: true, encoding: .utf8)
        XCTAssertEqual(runs.approvePending(), CrewRuns.projectStoppedNotice)
        try FileManager.default.removeItem(at: local)
        XCTAssertNil(runs.approvePending())
        await runs.job?.value
        XCTAssertEqual(run.calls.count, 2)
    }

    func testWithThePageClosedARunFromATerminalRefusesTheVoiceHandOffAndTheNotchApprove() async throws {
        makeConsole()
        try writePlan("t-9")
        run.answer(with: "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}",
                   "{\"crew_result\": \"changed\", \"task_id\": \"t-9\"}")
        XCTAssertNil(runs.start("Cut the latency", project: project.path))
        await runs.job?.value
        guard case .choice(let choice)? = runs.card else { return XCTFail("no card") }
        try append(ledgerRow("t-9", "r-1", result: "needs_approval"))
        skew.seconds = CrewConsole.settleSeconds + 1  // the run this app ended has settled

        try append(reserveRow("t-term", "r-9", at: "2026-12-03T11:50:00.000Z"))
        XCTAssertFalse(console.inFlight, "no poll has seen the run")
        var shown: [String] = []
        runs.onNotice = { _, text, _ in shown.append(text) }
        runs.answer(choice, selected: [CrewRuns.approve])
        XCTAssertEqual(shown, [CrewRuns.terminalRunNotice])
        XCTAssertEqual(runs.pending?.taskID, "t-9", "the plan stays beside a run from a terminal")
        XCTAssertEqual(run.calls.count, 1, "no second writer")
        runs.forgetPending()
        XCTAssertEqual(runs.startRefusal(), CrewRuns.terminalRunNotice)
        XCTAssertEqual(runs.start("Another task", project: project.path), CrewRuns.terminalRunNotice)
        XCTAssertEqual(run.calls.count, 1)

        try append(ledgerRow("t-term", "r-9", result: "changed", at: "2026-12-03T11:55:00.000Z"))
        XCTAssertNil(runs.startRefusal(), "the terminal run ended")
    }

    /// The page saw a run from a terminal and closed. The run ends while it is closed: nothing may keep
    /// refusing for it, and `inFlight` goes with the poll that fed it.
    func testClosingThePageLeavesNoStaleTerminalRunRefusal() async throws {
        makeConsole()
        try append(reserveRow("t-term", "r-9", at: "2026-12-03T11:50:00.000Z"))
        await console.tick()
        XCTAssertTrue(console.inFlight)
        XCTAssertTrue(console.external)
        XCTAssertEqual(runs.startRefusal(), CrewRuns.terminalRunNotice)

        console.stop()
        XCTAssertFalse(console.inFlight, "the poll is over: a run that ends now would leave it stale")
        XCTAssertFalse(console.external)
        try append(ledgerRow("t-term", "r-9", result: "changed", at: "2026-12-03T11:55:00.000Z"))
        XCTAssertNil(runs.startRefusal())
        run.answer(with: "Done.\n{\"crew_result\": \"changed\", \"task_id\": \"t-1\"}")
        XCTAssertNil(runs.start("Next task", project: project.path))
        await runs.job?.value
        XCTAssertEqual(run.calls.count, 1)
    }

    /// The plan was approved in a terminal, as the lead's text says to do, and the page is closed. The click
    /// drops the plan and its card, and it never runs the task again: not after the terminal's run ended, and
    /// not beside it while it still works.
    func testWithThePageClosedAPlanThatATerminalApprovedIsDroppedAtTheClick() async throws {
        makeConsole()
        try writePlan("t-9")
        run.answer(with: "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}",
                   "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-10\"}")
        XCTAssertNil(runs.start("Cut the latency", project: project.path))
        await runs.job?.value
        guard case .choice(let first)? = runs.card else { return XCTFail("no card") }
        try append(ledgerRow("t-9", "r-1", result: "needs_approval", at: "2026-12-03T11:00:00.000Z"))
        // The terminal's run works: the ledger has its reserve and no row for it yet.
        try append(reserveRow("t-9", "r-2", at: "2026-12-03T11:30:00.000Z"))
        XCTAssertFalse(console.inFlight, "no poll has seen any of it")
        var shown: [String] = []
        runs.onNotice = { _, text, _ in shown.append(text) }
        runs.answer(first, selected: [CrewRuns.approve])
        XCTAssertEqual(shown, [CrewRuns.planGone])
        XCTAssertNil(runs.pending)
        XCTAssertNil(runs.card)
        XCTAssertNil(runs.ask)
        XCTAssertEqual(run.calls.count, 1, "nothing started beside the terminal's run")

        // The terminal's run ends. A second plan is approved there and finished before the click.
        try append(ledgerRow("t-9", "r-2", result: "changed", at: "2026-12-03T11:40:00.000Z"))
        XCTAssertNil(runs.start("Second", project: project.path))
        await runs.job?.value
        guard case .choice(let second)? = runs.card else { return XCTFail("no second card") }
        try append(ledgerRow("t-10", "r-3", result: "needs_approval", at: "2026-12-03T11:45:00.000Z"))
        try append(reserveRow("t-10", "r-4", at: "2026-12-03T11:46:00.000Z"))
        try append(ledgerRow("t-10", "r-4", result: "changed", at: "2026-12-03T11:50:00.000Z"))
        shown.removeAll()
        runs.answer(second, selected: [CrewRuns.approve])
        XCTAssertEqual(shown, [CrewRuns.planGone])
        XCTAssertNil(runs.pending)
        XCTAssertNil(runs.card)
        XCTAssertEqual(run.calls.count, 2, "the finished task did not run again")
    }

    /// The plan was approved in a terminal, as the lead's text says to do: Approve here must not run it a
    /// second time, and the notch card goes.
    func testAPlanThatATerminalApprovedIsDroppedAndApproveCannotRunItAgain() async throws {
        makeConsole()
        try writePlan("t-9")
        run.answer(with: "Plan.\n{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}")
        console.send("Cut the latency")
        await runs.job?.value
        await console.job?.value
        XCTAssertNotNil(runs.card)
        try append(ledgerRow("t-9", "r-1", result: "needs_approval", at: "2026-12-03T11:00:00.000Z"))
        await console.tick()
        XCTAssertEqual(runs.pending?.taskID, "t-9", "the ledger shows it waiting")
        guard case .deciding = console.stage else { return XCTFail("\(console.stage)") }

        try append(reserveRow("t-9", "r-2", at: "2026-12-03T11:30:00.000Z"))
        try append(ledgerRow("t-9", "r-2", result: "changed", at: "2026-12-03T11:40:00.000Z"))
        await console.tick()
        XCTAssertNil(runs.pending)
        XCTAssertNil(runs.card)
        XCTAssertNil(runs.ask)
        XCTAssertNotEqual(console.stage, .running)
        console.selectedTaskID = "t-9"
        guard case .finished(let task) = console.stage else { return XCTFail("\(console.stage)") }
        XCTAssertEqual(task.state, .changed)
        console.approve()
        XCTAssertEqual(run.calls.count, 1, "the finished task did not run again")
    }

    func testAnApproveClickActsOnThePlanItShowedAndOnNoOther() async throws {
        makeConsole()
        try writePlan("t-9")
        run.answer(with: "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}",
                   "{\"crew_result\": \"changed\", \"task_id\": \"t-9\"}")
        console.send("Cut the latency")
        await runs.job?.value
        console.approve(taskID: "t-other")
        XCTAssertEqual(run.calls.count, 1, "the focus is not the plan that the button showed")
        XCTAssertNotNil(runs.pending)
        console.approve(taskID: "t-9")
        await runs.job?.value
        XCTAssertEqual(run.calls.count, 2)
    }

    func testTheRunThisAppStartedIsTheRunningStage() {
        makeConsole()
        runs.seedForSnapshot(running: CrewRuns.Run(task: "Fix", project: project.path, taskID: nil))
        XCTAssertEqual(console.stage, .running)
    }

    func testStoppedOverlaysTheStageAndRefusesSend() async throws {
        makeConsole()
        XCTAssertFalse(console.isStopped)
        crew.stopAll()
        await crew.step()
        XCTAssertTrue(console.isStopped)
        XCTAssertEqual(console.stage, .idle, "the stopped flag does not replace the stage")
        console.send("Task")
        XCTAssertEqual(console.notice, CrewRuns.allStoppedNotice)
        XCTAssertTrue(run.calls.isEmpty)
        XCTAssertTrue(console.stoppedByApp)
        XCTAssertTrue(console.resume())
        await crew.step()
        XCTAssertFalse(console.isStopped)
    }

    // MARK: The fence: STOP the app did not write, and the login pin

    private func writeKitStop(_ line: String = "stopped 2026-12-04T13:08:02.262Z account-pin\n") throws {
        try FileManager.default.createDirectory(at: crewHome, withIntermediateDirectories: true)
        try line.write(to: crewHome.appendingPathComponent("STOP"), atomically: true, encoding: .utf8)
    }

    /// A STOP from the kit keeps the stop and loses the Resume. The console shows who and when, offers the
    /// kit's own command, and every string that used to say "Resume" now says where.
    func testAStopThatTheAppDidNotWriteCannotBeLiftedFromTheApp() async throws {
        makeConsole()
        try writeKitStop()
        await crew.step()
        XCTAssertTrue(console.isStopped)
        XCTAssertFalse(console.stoppedByApp)
        XCTAssertEqual(console.stopInfo?.word, "account-pin")
        XCTAssertFalse(console.resume(), "no in-app lift")
        XCTAssertTrue(FileManager.default.fileExists(atPath: crewHome.appendingPathComponent("STOP").path))
        await crew.step()
        XCTAssertTrue(console.isStopped)

        XCTAssertEqual(console.resumeCommand, "'" + crewHome.appendingPathComponent("bin/crew").path + "' resume --global")
        XCTAssertEqual(console.stoppedText, CrewConsole.foreignStopText)
        XCTAssertEqual(console.lockReason, "Every Crew run is stopped from a terminal. Resume it there to change limits.")
        console.send("Task")
        XCTAssertEqual(console.notice, CrewRuns.allStoppedNotice)
        XCTAssertTrue(run.calls.isEmpty)
        for text in [console.stoppedText, console.lockReason ?? "", CrewStageView.foreignStopCaption] {
            XCTAssertFalse(text.contains("Resume first") || text.contains("until you resume") || text.contains("Resume to"), text)
            XCTAssertTrue(text.contains("terminal") || text.contains("Terminal"), text)
        }
        // The app's own STOP still lifts with one click.
        try FileManager.default.removeItem(at: crewHome.appendingPathComponent("STOP"))
        crew.stopAll()
        await crew.step()
        XCTAssertTrue(console.stoppedByApp)
        XCTAssertEqual(console.stoppedText, CrewConsole.appStopText)
        XCTAssertEqual(console.lockReason, "Every Crew run is stopped. Resume to change limits.")
        XCTAssertTrue(console.resume())
    }

    /// With no reading of the file at all, a STOP is the kit's.
    func testAStopWithNoReadingIsNotTheApps() {
        makeConsole()
        crew.seedTeamForSnapshot(project: project.path, team: [], CrewAgents.Extras(stopped: true))
        XCTAssertTrue(console.isStopped)
        XCTAssertFalse(console.stoppedByApp)
    }

    func testTheHeaderChipChoiceFollowsThePin() {
        typealias Strip = CrewHeaderStrip
        XCTAssertEqual(Strip.loginChoice(pin: .set("~/.claude-shob"), account: "default"), .runsAs("shob"))
        XCTAssertEqual(Strip.loginChoice(pin: .set("~/.claude-shob"), account: nil), .runsAs("shob"))
        XCTAssertEqual(Strip.loginChoice(pin: .unset, account: "shob"), .notPinned, "a free label is no proof of a pin")
        XCTAssertEqual(Strip.loginChoice(pin: .unset, account: nil), .notPinned)
        XCTAssertEqual(Strip.loginChoice(pin: .unknown, account: "shob"), .account("shob"), "today's chip")
        XCTAssertNil(Strip.loginChoice(pin: .unknown, account: ""))
        XCTAssertNil(Strip.loginChoice(pin: .unknown, account: nil))
    }

    func testAProjectWithNoLoginLocksTheBoxAndRefusesSend() async throws {
        try crewWriteRoster(project, agents: crewSampleAgents, pin: nil)
        makeConsole()
        crew.pinnedProject = project.path
        await crew.step()
        XCTAssertEqual(console.pin, .unset)
        XCTAssertEqual(console.pinCommand, "cd '" + project.path + "' && '" + crewHome.appendingPathComponent("bin/crew").path
                       + "' config set config_dir ")
        console.send("Task")
        XCTAssertEqual(console.notice, CrewRuns.notPinnedNotice)
        XCTAssertTrue(run.calls.isEmpty)
        // The owner pins in Terminal. The next read of the same file clears it, with no call to the kit.
        try crewWriteRoster(project, agents: crewSampleAgents, pin: "~/.claude-shob")
        await crew.step()
        XCTAssertEqual(console.pin, .set("~/.claude-shob"))
        XCTAssertEqual(console.pin.label, "shob")
        console.send("Task")
        XCTAssertNil(console.notice)
        await runs.job?.value
        XCTAssertEqual(run.calls.count, 1)
    }

    func testThePinResetsToUnknownWhenTheProjectChanges() async throws {
        let other = root.appendingPathComponent("other")
        try crewWriteRoster(other, agents: crewSampleAgents, pin: nil)
        makeConsole()
        crew.pinnedProject = project.path
        await crew.step()
        XCTAssertEqual(console.pin, .set("/Users/test/.claude-test"))
        console.selectProject(other.path)
        XCTAssertEqual(console.pin, .unknown, "never the old project's login")
        await crew.step()
        XCTAssertEqual(console.pin, .unset)
    }

    /// Only `setAutonomy` and `setTaskCap` ask the kit for a person (a pty through `/usr/bin/script`). Send, Resume,
    /// Stop and the reads never do.
    func testOnlyTheTwoLimitWritesAskForAPerson() async throws {
        makeConsole()
        run.answer(with: "Done.\n{\"crew_result\": \"changed\", \"task_id\": \"t-1\"}")
        console.send("Task")
        await runs.job?.value
        crew.stopAll()
        await crew.step()
        console.resume()
        await console.refresh()
        console.stopAll()
        XCTAssertTrue(cli.writes.isEmpty, "\(cli.writes)")
        XCTAssertFalse(cli.calls.isEmpty, "the reads ran")
        console.resume()
        await crew.step()
        console.setAutonomy(.l3)
        await console.job?.value
        console.setTaskCap(4)
        await console.job?.value
        XCTAssertEqual(cli.writes.map { $0.args.first }, ["autonomy", "config"])
        XCTAssertTrue(cli.writes.allSatisfy { $0.person })
    }

    // MARK: Send, plans and finished tasks

    func testSendStartsInTheProjectWithTheChosenDepth() async throws {
        makeConsole()
        run.answer(with: "Done.\n{\"crew_result\": \"changed\", \"task_id\": \"t-1\"}")
        console.setDepth(.quick)
        XCTAssertEqual(runs.depth, .quick)
        console.send("Fix the chord")
        await runs.job?.value
        let call = try XCTUnwrap(run.calls.first)
        XCTAssertEqual(call.folder, project.path)
        XCTAssertEqual(Array(call.arguments.dropFirst(2).prefix(7)),
                       ["--quiet", "--model", "sonnet", "--effort", "low", "--max-usd", "1.0"])
        XCTAssertEqual(call.task, "Fix the chord")
        XCTAssertNil(console.notice)
        XCTAssertEqual(CrewPrefs.load(defaults).depth, .quick, "the choice is saved")
    }

    func testAnEmptyOrABusySendSaysWhy() async throws {
        makeConsole()
        console.send("  ")
        XCTAssertEqual(console.notice, "The task is empty.")
        run.holds = true
        run.answer(with: "Done.\n{\"crew_result\": \"changed\", \"task_id\": \"t-1\"}")
        console.send("First")
        XCTAssertEqual(console.stage, .running)
        console.send("Second")
        XCTAssertEqual(console.notice, CrewRuns.busy)
        run.release.yield()
        await runs.job?.value
    }

    // MARK: The draft, the pager and the words of the Stage

    func testSendDraftClearsTheBoxAndKeepsTheTaskForTheUpArrow() async throws {
        makeConsole()
        run.answer(with: "Done.\n{\"crew_result\": \"changed\", \"task_id\": \"t-1\"}")
        console.drafts.draft = "  Cut the latency \n"
        console.sendDraft()
        XCTAssertNil(console.notice)
        XCTAssertEqual(console.drafts.draft, "")
        XCTAssertEqual(console.drafts.lastSent, "Cut the latency")
        await runs.job?.value
        XCTAssertEqual(run.calls.first?.task, "  Cut the latency \n".trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func testASendThatIsRefusedKeepsTheDraft() async throws {
        makeConsole()
        run.holds = true
        run.answer(with: "Done.\n{\"crew_result\": \"changed\", \"task_id\": \"t-1\"}")
        console.send("First")
        console.drafts.draft = "Second"
        console.sendDraft()
        XCTAssertEqual(console.notice, CrewRuns.busy)
        XCTAssertEqual(console.drafts.draft, "Second", "a refused task stays in the box")
        XCTAssertNil(console.drafts.lastSent)
        run.release.yield()
        await runs.job?.value

        console.drafts.draft = "  "
        console.sendDraft()
        XCTAssertEqual(console.notice, "The task is empty.")
        XCTAssertNil(console.drafts.lastSent)
    }

    func testTheNoteGoesWhenAPlanIsApprovedOrSetAsideAndStaysWhenTheClickIsRefused() async throws {
        makeConsole()
        try writePlan("t-9")
        run.answer(with: "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}",
                   "{\"crew_result\": \"changed\", \"task_id\": \"t-9\"}")
        console.send("Cut the latency")
        await runs.job?.value
        XCTAssertEqual(console.heldPlanID, "t-9", "this app holds the plan of its own run")
        console.drafts.setNote("Warm on launch", for: "t-9")
        crew.stopAll()
        await crew.step()
        console.approve(note: console.drafts.note(for: "t-9"))
        XCTAssertEqual(console.notice, CrewRuns.allStoppedNotice)
        XCTAssertEqual(console.drafts.note(for: "t-9"), "Warm on launch", "a refused Approve keeps the words")

        console.resume()
        await crew.step()
        console.approve(note: console.drafts.note(for: "t-9"))
        await runs.job?.value
        XCTAssertEqual(console.drafts.note(for: "t-9"), "")
        XCTAssertNil(console.heldPlanID)

        try writePlan("t-term")
        try append(ledgerRow("t-term", "r-1", result: "needs_approval"))
        await console.tick()
        console.selectedTaskID = "t-term"
        console.drafts.setNote("Later", for: "t-term")
        console.notNow()
        XCTAssertEqual(console.drafts.note(for: "t-term"), "")
    }

    /// A note answers one plan. Approve or Not now on plan B must not drop the note that waits for plan A.
    func testApprovingOrSettingAsideOnePlanKeepsTheNoteOfAnother() async throws {
        makeConsole()
        try writePlan("t-term")
        try append(ledgerRow("t-term", "r-1", result: "needs_approval"))
        await console.tick()
        console.selectedTaskID = "t-term"
        console.drafts.setNote("For another plan", for: "t-other")
        XCTAssertEqual(console.drafts.note(for: "t-term"), "", "plan B shows no note of plan A")
        console.notNow()
        XCTAssertEqual(console.drafts.note(for: "t-other"), "For another plan")
    }

    /// The page asks the console where the focus goes. A plan that waits has its note focused only when the note
    /// of that plan is empty: a field that takes the focus from code selects its text, and the next key replaces it.
    func testTheFocusTargetReadsTheNoteOfThePlanOnTheStage() async throws {
        makeConsole()
        try writePlan("t-term")
        try append(ledgerRow("t-term", "r-1", result: "needs_approval"))
        await console.tick()
        console.selectedTaskID = "t-term"
        guard case .deciding = console.stage else { return XCTFail("\(console.stage)") }
        XCTAssertEqual(console.focusTarget(), .note)
        console.drafts.setNote("Warm on launch", for: "t-term")
        XCTAssertNil(console.focusTarget(), "a note that came back is not selected")
        console.drafts.setNote("Words for plan A", for: "t-other")
        XCTAssertEqual(console.focusTarget(), .note, "the note of another plan does not hold the focus back")
    }

    func testTheComposerTakesTypingUnlessAPlanWaitsOrEverythingIsStopped() {
        let task = CrewTask(id: "t-1", project: "/p", title: "T", state: .waiting, at: now, costUSD: 0, runCount: 1)
        let steps = [CrewSetupStep(kind: .claude, done: false)]
        let table: [(CrewStage, Bool)] = [
            (.idle, true), (.running, true), (.external, true), (.finished(task), true),
            (.deciding(task), false), (.setup(steps), false),
        ]
        for (stage, accepts) in table {
            XCTAssertEqual(CrewConsole.composerAcceptsTyping(stage: stage, stopped: false), accepts, "\(stage)")
            XCTAssertFalse(CrewConsole.composerAcceptsTyping(stage: stage, stopped: true), "stopped \(stage)")
            XCTAssertFalse(CrewConsole.composerAcceptsTyping(stage: stage, stopped: false, unpinned: true), "unpinned \(stage)")
        }
    }

    func testThePagerCountsThePlansThatWaitInListOrder() {
        func waiting(_ id: String) -> CrewTask {
            CrewTask(id: id, project: "/p", title: id, state: .waiting, at: now, costUSD: 0, runCount: 1, needsYou: true)
        }
        let list = ["t-a", "t-b", "t-c"].map(waiting)
        XCTAssertNil(CrewConsole.pager(needsYou: [], shown: "t-a"))
        XCTAssertNil(CrewConsole.pager(needsYou: [waiting("t-a")], shown: "t-a"), "one plan needs no pager")
        XCTAssertNil(CrewConsole.pager(needsYou: list, shown: "t-gone"))
        XCTAssertEqual(CrewConsole.pager(needsYou: list, shown: "t-a"),
                       .init(position: 1, count: 3, previous: nil, next: "t-b"))
        XCTAssertEqual(CrewConsole.pager(needsYou: list, shown: "t-b"),
                       .init(position: 2, count: 3, previous: "t-a", next: "t-c"))
        XCTAssertEqual(CrewConsole.pager(needsYou: list, shown: "t-c"),
                       .init(position: 3, count: 3, previous: "t-b", next: nil))
        XCTAssertEqual(CrewConsole.pager(needsYou: list, shown: "t-b")?.words, "2 of 3")
    }

    /// Approve of a plan from a terminal would drop the plan that this app holds and its card, so the Stage
    /// disables the button and says why. `CrewRuns.approveExisting` refuses the same click.
    func testApproveIsBlockedForAnyPlanButTheOneThisAppHolds() {
        XCTAssertFalse(CrewConsole.approveBlocked(held: nil, shown: "t-a"))
        XCTAssertFalse(CrewConsole.approveBlocked(held: "t-a", shown: "t-a"))
        XCTAssertTrue(CrewConsole.approveBlocked(held: "t-b", shown: "t-a"))
        XCTAssertEqual(CrewConsole.approveHeldFirst, "Approve the plan this app holds first.")
    }

    func testTheWordAndTheHeadlineOfATaskThatIsOver() {
        func over(_ state: CrewTask.State, outcome: String? = nil, files: Int? = nil) -> CrewTask {
            var task = CrewTask(id: "t", project: "/p", title: "T", state: state, at: now, costUSD: 0, runCount: 1)
            task.outcome = outcome
            if let files {
                let list = (0..<files).map { "{\"path\":\"f\($0)\",\"added\":1,\"removed\":0}" }.joined(separator: ",")
                task.record = CrewRunRecord(data: Data("{\"v\":1,\"files\":[\(list)]}".utf8))
            }
            return task
        }
        let table: [(CrewTask, String, String)] = [
            (over(.changed, files: 3), "Done", "Changed 3 files"),
            (over(.changed, files: 1), "Done", "Changed 1 file"),
            (over(.changed, files: 0), "Done", "Changed"),
            (over(.changed), "Done", "Changed"),
            (over(.noChange), "Done", "No change"),
            (over(.blocked), "Blocked", "The run is blocked"),
            (over(.stopped, outcome: "budget"), "Stopped", "Stopped at the cap"),
            (over(.stopped, outcome: "window"), "Stopped", "Stopped at the cap"),
            (over(.stopped, outcome: "stopped"), "Stopped", "The run was stopped"),
            (over(.error), "Failed", "The run failed"),
            (over(.waiting), "Asks", "A plan waits"),
        ]
        for (task, word, headline) in table {
            let words = CrewStageView.words(task)
            XCTAssertEqual(words.word, word, "\(task.state) \(task.outcome ?? "")")
            XCTAssertEqual(words.headline, headline, "\(task.state) \(task.outcome ?? "")")
        }
    }

    func testTheVerdictIsOneShortLineElseTheWholeAnswerIsTheBody() {
        let empty = CrewStageView.verdict(" \n ")
        XCTAssertNil(empty.headline)
        XCTAssertNil(empty.body)

        let two = CrewStageView.verdict("I warmed the model. It loads on launch now.\n\n- Edited A")
        XCTAssertEqual(two.headline, "I warmed the model.")
        XCTAssertEqual(two.body, "It loads on launch now.\n\n- Edited A")

        let one = CrewStageView.verdict("Done.")
        XCTAssertEqual(one.headline, "Done.")
        XCTAssertNil(one.body)

        // A first sentence of 200 characters is a headline. One of 201 is a slab, so the answer is all body.
        let edge = String(repeating: "a", count: 199) + "."
        XCTAssertEqual(CrewStageView.verdict(edge + " More.").headline, edge)
        let slab = String(repeating: "a", count: 200) + ". More."
        XCTAssertNil(CrewStageView.verdict(slab).headline)
        XCTAssertEqual(CrewStageView.verdict(slab).body, slab)

        // A first sentence over two lines is no headline either.
        let broken = "First line\nsecond line. Third."
        XCTAssertNil(CrewStageView.verdict(broken).headline)
        XCTAssertEqual(CrewStageView.verdict(broken).body, broken)
    }

    /// The cap row names the total of a task and the summary line names the stop of one run ("this run stops at",
    /// asserted with the depth tests): two numbers, and the words say which is which.
    func testTheCapRowSaysThatTheCapIsTheTotalOfATask() {
        XCTAssertEqual(CrewLimitsCard.capCaption, "All runs of one task add up to this. A run stops lower to keep a reserve.")
    }

    func testAPlanThatWaitsIsDecidedFromTheStage() async throws {
        makeConsole()
        try writePlan("t-9")
        run.answer(with: "Plan ready.\n{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}",
                   "Done.\n{\"crew_result\": \"changed\", \"task_id\": \"t-9\"}")
        console.send("Cut the latency")
        await runs.job?.value
        // The ledger row is not read yet: the stage still shows the plan.
        guard case .deciding(let early) = console.stage else { return XCTFail("\(console.stage)") }
        XCTAssertEqual(early.id, "t-9")
        console.send("A second task")
        XCTAssertEqual(console.notice, CrewRuns.planWaits, "Send does not answer for the person")

        try append(ledgerRow("t-9", "r-1", result: "needs_approval"))
        await console.tick()
        guard case .deciding(let task) = console.stage else { return XCTFail("\(console.stage)") }
        XCTAssertEqual(task.plan?.goal, "Cut cold-start chord latency.")
        XCTAssertEqual(console.needsYou.map(\.id), ["t-9"])

        console.approve()
        await runs.job?.value
        let second = try XCTUnwrap(run.calls.last)
        XCTAssertEqual(Array(second.arguments.suffix(3)), ["--task-id", "t-9", "--approved"])
        XCTAssertNil(runs.pending)
        XCTAssertEqual(runs.lastTaskID, "t-9")
    }

    func testANoteGoesWithTheApprovalAsTheAnswer() async throws {
        makeConsole()
        try writePlan("t-9")
        run.answer(with: "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-9\"}",
                   "{\"crew_result\": \"changed\", \"task_id\": \"t-9\"}")
        console.send("Cut the latency")
        await runs.job?.value
        console.approve(note: "Warm on launch")
        await runs.job?.value
        let second = try XCTUnwrap(run.calls.last)
        XCTAssertTrue(second.task.contains("The owner's answer to the open question: Warm on launch"))
        XCTAssertEqual(second.folder, project.path)
    }

    func testAPlanFromATerminalIsApprovedWithItsGoal() async throws {
        makeConsole()
        try writePlan("t-term")
        try append(ledgerRow("t-term", "r-1", result: "needs_approval", at: "2026-12-03T05:00:00.000Z"))
        await console.tick()
        XCTAssertEqual(console.needsYou.map(\.id), ["t-term"])
        XCTAssertEqual(console.stage, .idle, "a task waits in the list until it is picked")
        console.selectedTaskID = "t-term"
        guard case .deciding(let task) = console.stage else { return XCTFail("\(console.stage)") }
        XCTAssertEqual(task.id, "t-term")

        run.answer(with: "{\"crew_result\": \"changed\", \"task_id\": \"t-term\"}")
        console.approve(note: "")
        await runs.job?.value
        let call = try XCTUnwrap(run.calls.first)
        XCTAssertEqual(Array(call.arguments.suffix(3)), ["--task-id", "t-term", "--approved"])
        XCTAssertTrue(call.task.hasPrefix("Cut cold-start chord latency."))
        XCTAssertEqual(call.folder, project.path)
        XCTAssertNil(console.selectedTaskID)
    }

    func testApproveWithNoPlanOnDiskSaysSo() async throws {
        makeConsole()
        try append(ledgerRow("t-lost", "r-1", result: "needs_approval"))
        await console.tick()
        console.selectedTaskID = "t-lost"
        console.approve()
        XCTAssertEqual(console.notice, CrewConsole.noPlan)
        XCTAssertEqual(CrewConsole.noPlan, "No plan on disk")
        XCTAssertTrue(run.calls.isEmpty)
    }

    func testNotNowSetsAPlanAsideAndWritesNothingIntoTheProject() async throws {
        makeConsole()
        try writePlan("t-term")
        try append(ledgerRow("t-term", "r-1", result: "needs_approval"))
        await console.tick()
        let before = try Data(contentsOf: ledger)
        let folder = project.appendingPathComponent(".crew/tasks/t-term")
        let listing = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        console.selectedTaskID = "t-term"
        console.notNow()
        XCTAssertTrue(console.needsYou.isEmpty)
        XCTAssertEqual(CrewPrefs.load(defaults).dismissed, ["t-term"])
        XCTAssertNil(console.selectedTaskID)
        await console.tick()
        XCTAssertTrue(console.needsYou.isEmpty, "the next read keeps it set aside")
        XCTAssertEqual(try Data(contentsOf: ledger), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), listing)
        XCTAssertEqual(tasks(), ["t-term"], "the task stays in the list")

        // Approve takes it back.
        console.selectedTaskID = "t-term"
        run.answer(with: "{\"crew_result\": \"changed\", \"task_id\": \"t-term\"}")
        console.approve()
        await runs.job?.value
        XCTAssertEqual(CrewPrefs.load(defaults).dismissed, [])
    }

    func testNotNowOnThePlanThatThisAppAsksDropsItsCard() async throws {
        makeConsole()
        run.answer(with: "{\"crew_result\": \"needs_approval\", \"task_id\": \"t-5\"}")
        console.send("Task")
        await runs.job?.value
        XCTAssertNotNil(runs.pending)
        console.notNow()
        XCTAssertNil(runs.pending)
        XCTAssertNil(runs.card)
        XCTAssertEqual(CrewPrefs.load(defaults).dismissed, ["t-5"])
    }

    func testTheLastRunOfThisAppIsTheFinishedStageWithItsAnswer() async throws {
        makeConsole()
        run.answer(with: "I warmed the model.\n{\"crew_result\": \"changed\", \"task_id\": \"t-1\"}")
        console.send("Warm it")
        await runs.job?.value
        try append(ledgerRow("t-1", "r-1", result: "changed"))
        await console.tick()
        guard case .finished(let task) = console.stage else { return XCTFail("\(console.stage)") }
        XCTAssertEqual(task.id, "t-1")
        XCTAssertEqual(console.answerText(for: task), "I warmed the model.", "no record: the app's own text")

        // With a record, the record's text wins.
        let record = #"{"v":1,"run_id":"r-1","task_id":"t-1","task":"Warm it","result":"From the record.","truncated":false}"#
        let folder = project.appendingPathComponent(".crew/tasks/t-1")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try record.write(to: folder.appendingPathComponent("run-r-1.json"), atomically: true, encoding: .utf8)
        let rebuilt = CrewHistory()
        let snapshot = await rebuilt.read(project: project.path, now: now)
        XCTAssertEqual(console.answerText(for: try XCTUnwrap(snapshot.tasks.first)), "From the record.")
    }

    func testAPickedTaskShowsAsFinishedOrDeciding() async throws {
        makeConsole()
        try append(ledgerRow("t-a", "r-1", result: "changed", at: "2026-12-03T09:00:00.000Z"))
        try append(ledgerRow("t-b", "r-2", result: "needs_approval", at: "2026-12-03T10:00:00.000Z"))
        await console.tick()
        XCTAssertEqual(console.stage, .idle)
        console.selectedTaskID = "t-a"
        guard case .finished(let a) = console.stage else { return XCTFail("\(console.stage)") }
        XCTAssertEqual(a.state, .changed)
        console.selectedTaskID = "t-b"
        guard case .deciding(let b) = console.stage else { return XCTFail("\(console.stage)") }
        XCTAssertEqual(b.state, .waiting)
        console.selectedTaskID = "t-gone"
        XCTAssertEqual(console.stage, .idle)
    }

    func testARunThatEndsWithNoTaskLeavesItsWordsAsTheRunNotice() async throws {
        makeConsole()
        run.holds = true
        run.answer(with: "")
        console.send("Task")
        await console.tick()  // the run is seen working
        run.release.yield()
        await runs.job?.value
        XCTAssertEqual(console.runNotice, "The Crew stopped: STOP file is set")
        await console.tick()
        XCTAssertEqual(console.runNotice, "The Crew stopped: STOP file is set")
        XCTAssertNil(runs.lastTaskID)
        XCTAssertEqual(console.stage, .idle)
    }

    func testStopRunCancelsOnlyThisAppsRun() async throws {
        makeConsole()
        console.stopRun()
        XCTAssertEqual(run.cancels, 0, "nothing to stop")
        run.holds = true
        run.answer(with: "late")
        console.send("Task")
        XCTAssertEqual(console.stage, .running)
        console.stopRun()
        XCTAssertEqual(run.cancels, 1)
        XCTAssertNil(runs.running)
        XCTAssertEqual(console.runNotice, "Stopped")
        await runs.job?.value
        XCTAssertEqual(console.stage, .idle)
    }

    func testARunWithNoResultLineIsFoundInTheLedger() async throws {
        makeConsole()
        run.answer(with: "It ran out of budget.")
        console.send("A big task")
        await runs.job?.value
        XCTAssertNil(runs.lastTaskID, "the text has no crew_result line")
        XCTAssertEqual(console.stage, .idle, "no row in the ledger yet")
        XCTAssertEqual(console.runNotice, "It ran out of budget.")
        // The kit wrote its row, with the time of its own clock. A second later: the format cuts to
        // the millisecond, so a row made in the same millisecond as the start sorted before it.
        try append(ledgerRow("t-late", "r-9", result: "no_change", outcome: "budget",
                             at: CrewEvent.format(Date().addingTimeInterval(1))))
        await console.tick()
        guard case .finished(let task) = console.stage else { return XCTFail("\(console.stage)") }
        XCTAssertEqual(task.id, "t-late")
        XCTAssertEqual(task.state, .stopped, "a cap stopped it: a guard that worked, not a failure")
        XCTAssertEqual(CrewStageView.words(task).headline, "Stopped at the cap")
        XCTAssertNil(console.runNotice)
        XCTAssertEqual(console.answerText(for: task), "It ran out of budget.")
        // An older row is not this run's.
        try append(ledgerRow("t-old", "r-8", result: "changed", at: "2026-12-03T09:00:00.000Z"))
        await console.tick()
        XCTAssertEqual(console.stage, .finished(try XCTUnwrap(console.tasks.first { $0.id == "t-late" })))
    }

    // MARK: Limits

    func testLimitsAreReadOnlyWhileARunWorksOrEverythingIsStopped() async throws {
        makeConsole()
        XCTAssertNil(console.lockReason)
        runs.seedForSnapshot(running: CrewRuns.Run(task: "Fix", project: project.path, taskID: nil))
        XCTAssertNotNil(console.lockReason)
        console.setAutonomy(.l3)
        console.setTaskCap(4)
        XCTAssertNil(console.job)
        XCTAssertTrue(cli.writes.isEmpty)

        makeConsole()
        try append(reserveRow("t-term", "r-1", at: "2026-12-03T11:50:00.000Z"))
        await console.tick()
        XCTAssertNotNil(console.lockReason, "in flight")
        console.setAutonomy(.l1)
        XCTAssertTrue(cli.writes.isEmpty)

        makeConsole()
        crew.stopAll()
        await crew.step()
        XCTAssertNotNil(console.lockReason, "stopped")
        console.setTaskCap(5)
        XCTAssertTrue(cli.writes.isEmpty)
    }

    func testAutonomyHasOnlyThreeLevels() {
        XCTAssertEqual(CrewAutonomy.allCases.map(\.rawValue), ["L1", "L2", "L3"])
        XCTAssertNil(CrewAutonomy(rawValue: "L4"))
        XCTAssertNil(CrewAutonomy(rawValue: "L5"))
    }

    func testSettingTheLevelRunsUnderAPtyAndReadsItBack() async throws {
        makeConsole()
        await console.refreshLimits()
        XCTAssertEqual(console.budget?.configuredLevel, "L2")
        console.setAutonomy(.l3)
        await console.job?.value
        let write = try XCTUnwrap(cli.writes.first)
        XCTAssertEqual(write.args, ["autonomy", "L3"])
        XCTAssertEqual(write.folder, project.path)
        XCTAssertEqual(cli.writes.count, 1)
        XCTAssertEqual(console.budget?.configuredLevel, "L3")
        XCTAssertNil(console.limitsError)
        XCTAssertTrue(cli.calls.dropFirst(2).contains { $0.args == ["budget", "--json"] }, "it read the level back")
    }

    func testALevelThatDidNotTakeIsAnError() async throws {
        makeConsole()
        cli.ignoreWrites = true
        console.setAutonomy(.l3)
        await console.job?.value
        XCTAssertEqual(console.limitsError, "Set L3, but the kit reports L2.")
    }

    func testALoweredLevelShowsWhatIsSetAndWhatRuns() async throws {
        makeConsole()
        cli.setLevels(running: "L2", configured: "L3")
        await console.refreshLimits()
        XCTAssertEqual(console.levelNote, "Set L3, running L2")
        cli.setLevels(running: "L3", configured: "L3")
        await console.refreshLimits()
        XCTAssertNil(console.levelNote)
    }

    func testTheKitsRefusalOfALevelIsShown() async throws {
        makeConsole()
        // A kit that sees a run in flight exits 10.
        let refusing = CrewConsole(
            agents: crew, runs: runs, history: CrewHistory(),
            cli: CrewCLI(shim: crewHome.appendingPathComponent("bin/crew"), home: home,
                         launch: { _, _, _ in .init(status: 10, text: "crew: a run is in flight; change the level after it ends\n") }),
            defaults: defaults, home: home, now: { [now] in now }, summaryDelay: .zero)
        refusing.setAutonomy(.l1)
        await refusing.job?.value
        XCTAssertEqual(refusing.limitsError, "a run is in flight; change the level after it ends")
    }

    func testTheTaskCapIsWrittenAndReadBack() async throws {
        makeConsole()
        await console.refreshLimits()
        XCTAssertEqual(console.taskCap?.value, 3.0)
        XCTAssertEqual(console.taskCap?.min, 1.05)
        XCTAssertEqual(console.taskCap?.max, 25.0)
        console.setTaskCap(4.004)
        await console.job?.value
        let write = try XCTUnwrap(cli.writes.first)
        XCTAssertEqual(write.args, ["config", "set", "task_cap_usd", "4.00", "--json"])
        XCTAssertEqual(console.taskCap?.value, 4.0)
        XCTAssertNil(console.limitsError)
    }

    func testACapThatDidNotTakeOrWasRefusedIsAnError() async throws {
        makeConsole()
        cli.ignoreWrites = true
        console.setTaskCap(4)
        await console.job?.value
        XCTAssertEqual(console.limitsError, "Set $4.00, but the kit reports $3.00.")

        cli.refuseCap = .init(status: 10, text: "crew: a run is in flight; change the cap after it ends\n{\"ok\":false,\"error\":\"a run is in flight; change the cap after it ends\"}\n")
        console.setTaskCap(5)
        await console.job?.value
        XCTAssertEqual(console.limitsError, "a run is in flight; change the cap after it ends")
    }

    // MARK: Old kit and the summary line

    func testAKitThatRejectsTheFlagsFallsBackToStandard() async throws {
        var prefs = CrewPrefs()
        prefs.project = project.path
        prefs.depth = .quick
        prefs.save(defaults)
        cli.oldKit = true
        makeConsole()
        XCTAssertEqual(runs.depth, .quick)
        XCTAssertFalse(console.kitOutdated)
        await console.refresh()
        XCTAssertTrue(console.kitOutdated)
        XCTAssertEqual(runs.depth, .standard, "the run goes out as Standard")
        XCTAssertEqual(console.depth, .quick, "the choice stays for when the kit is updated")
        XCTAssertNil(console.taskCap)
        XCTAssertNil(console.depthSummary)

        run.answer(with: "{\"crew_result\": \"no_change\", \"task_id\": \"t-1\"}")
        console.send("Task")
        await runs.job?.value
        XCTAssertFalse(try XCTUnwrap(run.calls.first).arguments.contains("--model"))

        cli.oldKit = false
        await console.refreshLimits()
        XCTAssertFalse(console.kitOutdated)
        XCTAssertEqual(runs.depth, .quick)
    }

    func testTheSummaryLineComesFromTheKitsDryRun() async throws {
        makeConsole()
        await console.refreshSummary()
        XCTAssertEqual(console.depthSummary, "Standard \u{B7} Opus high \u{B7} this run stops at $2.00")
        console.setDepth(.quick)
        await console.refreshSummary()
        XCTAssertEqual(console.depthSummary, "Quick \u{B7} Sonnet low \u{B7} this run stops at $0.70")
        let dry = try XCTUnwrap(cli.calls.last)
        XCTAssertEqual(dry.args, ["run", "--dry-run", "--model", "sonnet", "--effort", "low", "--max-usd", "1.0", "preview"])
        XCTAssertFalse(dry.person)
    }

    func testTheSummaryShowsTheKitsRefusal() {
        let refused = CrewCLI.Result(status: 4, text: "crew: STOP file is set\n")
        XCTAssertEqual(CrewConsole.summary(depth: .standard, result: refused), "STOP file is set")
        XCTAssertNil(CrewConsole.summary(depth: .standard, result: .init(status: 0, text: "garbage\n")))
        XCTAssertNil(CrewConsole.summary(depth: .standard, result: .init(status: 3, text: "")))
    }

    // MARK: Projects

    func testAddingAFolderNeedsACrewAndPinsIt() throws {
        makeConsole()
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        XCTAssertEqual(console.addProject(other.path), "This folder has no .crew/crew.json. Run crew init there first.")
        XCTAssertEqual(console.project, project.path)

        try crewWriteRoster(other, agents: crewSampleAgents)
        XCTAssertNil(console.addProject(other.path + "/"))
        XCTAssertEqual(console.project, other.path)
        XCTAssertEqual(crew.pinnedProject, other.path)
        XCTAssertEqual(CrewPrefs.load(defaults).project, other.path)
        XCTAssertEqual(CrewPrefs.load(defaults).projects, [other.path])
        XCTAssertEqual(console.projects, [other.path])
        console.selectProject(project.path)
        XCTAssertEqual(console.projects, [project.path, other.path])
    }

    func testSwitchingProjectsDropsWhatBelongedToTheOldOne() async throws {
        makeConsole()
        try append(ledgerRow("t-a", "r-1", result: "changed"))
        await console.tick()
        XCTAssertEqual(tasks(), ["t-a"])
        let other = root.appendingPathComponent("other")
        try crewWriteRoster(other, agents: crewSampleAgents)
        XCTAssertNil(console.addProject(other.path))
        XCTAssertTrue(console.tasks.isEmpty)
        XCTAssertNil(console.budget)
        await console.tick()
        XCTAssertTrue(console.tasks.isEmpty, "the other project has no ledger")
    }

    func testTheFirstProjectTheEventsShowIsSavedAndPinned() async throws {
        defaults.removePersistentDomain(forName: suite)
        makeConsole()
        XCTAssertNil(console.project)
        // The events pick a project by name: a temporary folder counts as a kit test there.
        crew.seedTeamForSnapshot(project: project.path, team: [])
        XCTAssertEqual(console.project, project.path)
        XCTAssertNil(CrewPrefs.load(defaults).project)
        await console.tick()
        XCTAssertEqual(CrewPrefs.load(defaults).project, project.path)
        XCTAssertEqual(crew.pinnedProject, project.path, "it does not move with the next event")
    }

    func testTheInitPinsTheSavedProjectAndTheDepth() {
        var prefs = CrewPrefs()
        prefs.project = project.path
        prefs.depth = .deep
        prefs.save(defaults)
        makeConsole()
        XCTAssertEqual(crew.pinnedProject, project.path)
        XCTAssertEqual(crew.project, project.path)
        XCTAssertEqual(runs.depth, .deep)
    }

    // MARK: Lifecycle

    func testOpeningAndClosingTellsTheApp() async throws {
        makeConsole()
        var opened: [Bool] = []
        console.onOpen = { opened.append($0) }
        console.start()
        console.start()
        XCTAssertEqual(opened, [true], "a second start does nothing")
        console.stop()
        XCTAssertEqual(opened, [true, false])
    }

    func testTheHeaderStripDataComesFromBudget() async throws {
        makeConsole()
        await console.refresh()
        XCTAssertEqual(console.budget?.account, "shob")
        XCTAssertEqual(console.budget?.level, "L2")
        XCTAssertEqual(console.budget?.fiveHour?.reading, 38)
        XCTAssertNil(console.budget?.sevenDay?.reading, "an unknown reading is never drawn")
        XCTAssertEqual(console.budget?.today?.spentUSD, 1.24)
        XCTAssertEqual(console.depthSummary, "Standard \u{B7} Opus high \u{B7} this run stops at $2.00")
    }
    // MARK: Live

    /// Against the real kit in a scratch project, with a fake `claude`: `CREW_LIVE_DIR` holds
    /// `home/.crew` (an installed kit), `home/.local/bin/claude` (a wrapper that reads the scenario from
    /// `scenario`) and `proj` (a git repo with a crew). It skips when the variable is not set.
    func testLiveAgainstTheRealKit() async throws {
        guard let dir = ProcessInfo.processInfo.environment["CREW_LIVE_DIR"] else { throw XCTSkip("CREW_LIVE_DIR is not set") }
        let live = URL(fileURLWithPath: dir)
        let liveHome = live.appendingPathComponent("home")
        let liveCrew = liveHome.appendingPathComponent(".crew")
        let liveProject = live.appendingPathComponent("proj")
        func scenario(_ name: String) throws {
            try name.write(to: live.appendingPathComponent("scenario"), atomically: true, encoding: .utf8)
        }
        var prefs = CrewPrefs()
        prefs.project = liveProject.path
        prefs.save(defaults)
        let agents = CrewAgents(crewHome: liveCrew, defaults: defaults)
        let liveRuns = CrewRuns(crewHome: liveCrew, home: liveHome)
        let live1 = CrewConsole(agents: agents, runs: liveRuns, history: CrewHistory(), defaults: defaults,
                                home: liveHome, summaryDelay: .zero)
        console = live1
        live1.handOffAllowed = true
        func eventually(_ seconds: Double, _ check: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if await check() { return true }
                try? await Task.sleep(for: .milliseconds(200))
            }
            return await check()
        }

        await live1.refresh()
        XCTAssertEqual(live1.stage, .idle, "\(live1.setup)")
        XCTAssertFalse(live1.kitOutdated)
        XCTAssertEqual(live1.budget?.level, "L2")
        XCTAssertEqual(live1.budget?.fiveHour?.reading == nil, live1.budget?.fiveHour?.unknown != false,
                       "a gauge reads only a number the kit trusts")
        XCTAssertEqual(live1.taskCap?.value, 3.0)
        XCTAssertNotNil(live1.taskCap?.min)
        XCTAssertEqual(live1.depthSummary, "Standard \u{B7} Opus high \u{B7} this run stops at $2.00")
        live1.setDepth(.quick)
        await live1.refreshSummary()
        XCTAssertEqual(live1.depthSummary, "Quick \u{B7} Sonnet low \u{B7} this run stops at $0.70")
        live1.setDepth(.standard)

        // The writes that need a person, under a pty.
        live1.setAutonomy(.l3)
        await live1.job?.value
        XCTAssertNil(live1.limitsError)
        XCTAssertEqual(live1.budget?.configuredLevel, "L3")
        live1.setAutonomy(.l2)
        await live1.job?.value
        XCTAssertEqual(live1.budget?.configuredLevel, "L2")
        live1.setTaskCap(4)
        await live1.job?.value
        XCTAssertNil(live1.limitsError)
        XCTAssertEqual(live1.taskCap?.value, 4.0)
        live1.setTaskCap(0.5)
        await live1.job?.value
        XCTAssertNotNil(live1.limitsError, "below the minimum: \(live1.limitsError ?? "nil")")
        live1.setTaskCap(3)
        await live1.job?.value
        XCTAssertEqual(live1.taskCap?.value, 3.0)

        // A task, to its end.
        try scenario("success")
        live1.send("Add one line to a.txt")
        XCTAssertEqual(live1.stage, .running)
        await liveRuns.job?.value
        await live1.tick()
        guard case .finished(let task) = live1.stage else { return XCTFail("\(live1.stage) \(live1.notice ?? "") \(liveRuns.lastResult ?? "")") }
        XCTAssertEqual(task.state, .changed)
        XCTAssertNotNil(task.record, "the kit wrote a run record")
        XCTAssertEqual(task.title, "Add one line to a.txt")
        XCTAssertNotNil(live1.answerText(for: task))
        XCTAssertNotNil(live1.budget)

        // A stop, to its end: SIGINT reaches the runner, which writes a stopped row.
        try scenario("slow")
        live1.send("A slow task")
        XCTAssertEqual(live1.stage, .running)
        try await Task.sleep(for: .seconds(2))
        live1.stopRun()
        XCTAssertNil(liveRuns.running)
        let stopped = await eventually(15) {
            await live1.tick()
            return live1.tasks.first?.state == .stopped
        }
        XCTAssertTrue(stopped, "\(live1.tasks.map { "\($0.id) \($0.state)" })")
        await live1.refreshLimits()
        XCTAssertNil(live1.lockReason, "a stopped run leaves nothing in flight")
    }
}
