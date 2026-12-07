import XCTest

@testable import WhisperMaster

final class CrewHistoryTests: XCTestCase {
    private var project: URL!
    private var ledger: URL { project.appendingPathComponent(".crew/ledger.jsonl") }
    private var tasks: URL { project.appendingPathComponent(".crew/tasks") }
    private let history = CrewHistory()
    private let now = crewDate("2026-12-03T12:00:00.000Z")

    override func setUpWithError() throws {
        project = try CrewTestFiles.makeFolder()
        try FileManager.default.createDirectory(at: tasks, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: project)
    }

    // MARK: Fixtures

    private func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self) + "\n"
    }

    private func run(_ task: String?, _ id: String, at ts: String = "2026-12-03T11:00:00.000Z", purpose: String = "task",
                     result: String? = "changed", outcome: String = "ok", cost: Double = 0.5,
                     before: Double? = nil, after: Double? = nil) -> String {
        json(["t": "run", "v": 1, "ts": ts, "run_id": id, "task_id": task as Any? ?? NSNull(), "purpose": purpose,
              "agent": "lead", "model": "opus", "effort": "high", "cost_usd": cost, "duration_ms": 4000,
              "win_before": ["five_hour": before as Any? ?? NSNull(), "seven_day": 1] as [String: Any],
              "win_after": ["five_hour": after as Any? ?? NSNull(), "seven_day": 1] as [String: Any],
              "crew_result": result as Any? ?? NSNull(), "outcome": outcome, "exit_code": 0])
    }

    private func reserve(_ task: String?, _ id: String, at ts: String, pid: Int32? = nil) -> String {
        var row: [String: Any] = ["t": "reserve", "v": 1, "ts": ts, "run_id": id, "task_id": task as Any? ?? NSNull(),
                                  "agent": "lead", "cap_usd": 2.0]
        if let pid { row["pid"] = Int(pid) }
        return json(row)
    }

    private func write(_ rows: String...) throws {
        try rows.joined().write(to: ledger, atomically: true, encoding: .utf8)
    }

    private func append(_ text: String) throws { try CrewTestFiles.append(text, to: ledger) }

    private func snapshot(dismissed: Set<String> = [], at date: Date? = nil) async -> CrewHistorySnapshot {
        await history.read(project: project.path, dismissed: dismissed, now: date ?? now)
    }

    private func folder(_ task: String) throws -> URL {
        let url = tasks.appendingPathComponent(task)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Peek

    /// What a click reads when no page polls: the ledger as it is, with no cache and no plan folder.
    func testPeekReadsTheLedgerAsItIsAndAgreesWithRead() async throws {
        XCTAssertEqual(CrewHistory.peek(project: project.path, now: now), CrewHistorySnapshot())
        try write(
            run("t-a", "r-1", result: "needs_approval"),
            run("t-b", "r-2", result: "needs_approval"),
            reserve("t-b", "r-3", at: "2026-12-03T11:30:00.000Z"),
            reserve("t-c", "r-4", at: "2026-12-03T11:45:00.000Z"))
        let peeked = CrewHistory.peek(project: project.path, now: now)
        XCTAssertEqual(peeked.tasks.map(\.id), ["t-b", "t-a"])
        XCTAssertEqual(peeked.tasks.map(\.needsYou), [false, true], "t-b was resumed by a reserve after its row")
        XCTAssertTrue(peeked.inFlight, "t-c has an open reserve, 15 minutes old")
        let read = await snapshot()
        XCTAssertEqual(read.tasks.map(\.needsYou), peeked.tasks.map(\.needsYou))
        XCTAssertEqual(read.inFlight, peeked.inFlight)

        try append(run("t-c", "r-4"))
        XCTAssertFalse(CrewHistory.peek(project: project.path, now: now).inFlight, "its row closed the reserve")
        XCTAssertTrue(CrewHistory.peek(project: project.path, now: now.addingTimeInterval(15 * 24 * 3600))
            .tasks.allSatisfy { !$0.needsYou }, "a plan older than 14 days waits for nobody")
    }

    /// The claim in `peek`'s comment: it reads only the end of a long ledger, a click's cost and not a stall,
    /// and the newest rows are the ones it keeps.
    func testPeekReadsOnlyTheEndOfALongLedgerInMillisecondsNotSeconds() throws {
        var rows = ""
        for index in 0..<900 { rows += run("t-\(index)", "r-\(index)", result: "changed") }
        rows += run("t-last", "r-last", result: "needs_approval")
        try write(rows)
        XCTAssertGreaterThan(try XCTUnwrap(FileManager.default.attributesOfItem(atPath: ledger.path)[.size] as? Int), 256 * 1024)
        let began = Date()
        let peeked = CrewHistory.peek(project: project.path, now: now)
        let seconds = Date().timeIntervalSince(began)
        print("peek of a long ledger: \(Int(seconds * 1000)) ms, \(peeked.tasks.count) tasks")
        XCTAssertEqual(peeked.tasks.first?.id, "t-last")
        XCTAssertLessThan(peeked.tasks.count, 300, "only the end was read")
        XCTAssertLessThan(seconds, 0.5)
    }

    // MARK: The ledger

    func testNoLedgerGivesAnEmptySnapshot() async {
        let snap = await snapshot()
        XCTAssertEqual(snap, CrewHistorySnapshot())
    }

    func testRowsGroupByTaskAndTheLastRowGivesTheState() async throws {
        try write(
            run("t-a", "r-1", at: "2026-12-03T09:00:00.000Z", result: "needs_approval", cost: 0.45, before: 80, after: 82),
            run("t-b", "r-2", at: "2026-12-03T09:30:00.000Z", result: "no_change", cost: 0.4),
            run("t-a", "r-3", at: "2026-12-03T10:00:00.000Z", result: "changed", cost: 0.8, before: 82, after: 86))
        let snap = await snapshot()
        XCTAssertEqual(snap.tasks.map(\.id), ["t-a", "t-b"], "newest run first")
        let a = snap.tasks[0]
        XCTAssertEqual(a.state, .changed)
        XCTAssertEqual(a.runCount, 2)
        XCTAssertEqual(a.costUSD, 1.25, accuracy: 0.0001)
        XCTAssertEqual(a.runID, "r-3")
        XCTAssertEqual(a.at, crewDate("2026-12-03T10:00:00.000Z"))
        XCTAssertEqual(a.model, "opus")
        XCTAssertEqual(a.effort, "high")
        XCTAssertEqual(a.durationMs, 4000)
        XCTAssertEqual(a.fiveHourDelta ?? 0, 4, accuracy: 0.0001)
        XCTAssertEqual(snap.tasks[1].state, .noChange)
        XCTAssertNil(snap.tasks[1].fiveHourDelta)
    }

    func testTheWindowChangeNeedsBothReadings() async throws {
        try write(run("t-a", "r-1", before: nil, after: 90), run("t-b", "r-2", before: 90, after: nil))
        let snap = await snapshot()
        XCTAssertTrue(snap.tasks.allSatisfy { $0.fiveHourDelta == nil })
    }

    func testOnlyRowsOfPurposeTaskWithATaskIDCount() async throws {
        try write(
            run(nil, "r-1", purpose: "probe"),
            run("t-loop", "r-2", purpose: "loop"),
            run(nil, "r-3", purpose: "task"),
            json(["t": "event", "v": 1, "ts": "2026-12-03T11:00:00.000Z", "kind": "refuse", "detail": "task-cap"]),
            run("t-a", "r-4"))
        let snap = await snapshot()
        XCTAssertEqual(snap.tasks.map(\.id), ["t-a"])
    }

    func testStateMappingFollowsTheTable() {
        let table: [(String?, String?, CrewTask.State)] = [
            ("needs_approval", "ok", .waiting), ("changed", "ok", .changed), ("no_change", "ok", .noChange),
            ("blocked", "ok", .blocked), (nil, "stopped", .stopped), ("changed", "stopped", .stopped),
            (nil, "error", .error), (nil, "crash", .error),
            // A cap or a window stopped it: a guard that worked, not a failure.
            (nil, "budget", .stopped), (nil, "window", .stopped),
            // The kit writes no_change for a run that ended with no result line.
            ("no_change", "budget", .stopped), ("needs_approval", "error", .error),
        ]
        for (word, outcome, state) in table {
            XCTAssertEqual(CrewHistory.state(crewResult: word, outcome: outcome), state, "\(word ?? "nil") \(outcome ?? "nil")")
        }
    }

    func testAWindowChangeThatIsNoPercentIsDropped() async throws {
        try write(run("t-a", "r-1", before: 0, after: 1e300), run("t-b", "r-2", before: 10, after: 14),
                  run("t-c", "r-3", before: 90, after: 2))
        let snap = await snapshot()
        let delta = Dictionary(uniqueKeysWithValues: snap.tasks.map { ($0.id, $0.fiveHourDelta) })
        XCTAssertEqual(delta["t-a"] ?? 0, nil, "Int() of it would trap")
        XCTAssertEqual(delta["t-b"] ?? nil, 4)
        XCTAssertEqual(delta["t-c"] ?? nil, -88, "a reset is negative and kept")
    }

    func testTheLastRunsOutcomeIsKept() async throws {
        try write(run("t-a", "r-1", result: "no_change", outcome: "budget"), run("t-b", "r-2"))
        let snap = await snapshot()
        XCTAssertEqual(snap.tasks.map(\.outcome), ["ok", "budget"])
    }

    func testAPartialLastLineAndGarbageAreIgnored() async throws {
        try write(run("t-a", "r-1"), "not json\n", "{\"t\":\"run\"}\n")
        try append(String(run("t-b", "r-2").dropLast(30)))
        let snap = await snapshot()
        XCTAssertEqual(snap.tasks.map(\.id), ["t-a"])
    }

    func testAnUnsafeTaskIDIsIgnored() async throws {
        try write(run("../etc", "r-1"), run("a/b", "r-2"), run(".hidden", "r-3"), run("t-ok", "r-4"))
        let snap = await snapshot()
        XCTAssertEqual(snap.tasks.map(\.id), ["t-ok"])
    }

    func testOnlyTheTailIsRead() async throws {
        let first = run("t-old", "r-1")
        let second = run("t-new", "r-2")
        try write(first, second)
        // A tail that starts inside the first row drops that row and keeps the second.
        let small = CrewHistory(tailBytes: second.utf8.count + 10)
        let snap = await small.read(project: project.path, now: now)
        XCTAssertEqual(snap.tasks.map(\.id), ["t-new"])
    }

    // MARK: In flight

    func testAReserveWithNoRunIsInFlightForThirtyMinutes() async throws {
        try write(run("t-a", "r-1"), reserve("t-b", "r-2", at: "2026-12-03T11:40:00.000Z"))
        var snap = await snapshot(at: crewDate("2026-12-03T12:09:00.000Z"))
        XCTAssertTrue(snap.inFlight)
        snap = await snapshot(at: crewDate("2026-12-03T12:11:00.000Z"))
        XCTAssertFalse(snap.inFlight, "31 minutes old: a crashed run, not a working one")
    }

    func testAReserveWhoseRunLivesIsInFlightPastThirtyMinutesAndADeadOneIsNot() async throws {
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        let late = crewDate("2026-12-03T14:00:00.000Z")  // two hours after the reserve
        try write(reserve("t-b", "r-2", at: "2026-12-03T12:00:00.000Z", pid: ProcessInfo.processInfo.processIdentifier))
        var snap = await snapshot(at: late)
        XCTAssertTrue(snap.inFlight, "the run lives: it is no crash")
        try write(reserve("t-b", "r-2", at: "2026-12-03T12:00:00.000Z", pid: gone.processIdentifier))
        snap = await snapshot(at: late)
        XCTAssertFalse(snap.inFlight)
        snap = await snapshot(at: crewDate("2026-12-03T12:01:00.000Z"))
        XCTAssertFalse(snap.inFlight, "a dead pid ends it at once")
        try write(reserve("t-b", "r-2", at: "2026-12-02T10:00:00.000Z", pid: ProcessInfo.processInfo.processIdentifier))
        snap = await snapshot()
        XCTAssertFalse(snap.inFlight, "a pid does not hold a reserve for more than a day")
    }

    func testARunRowClosesItsReserve() async throws {
        try write(reserve("t-a", "r-1", at: "2026-12-03T11:55:00.000Z"), run("t-a", "r-1", at: "2026-12-03T11:58:00.000Z"))
        let snap = await snapshot()
        XCTAssertFalse(snap.inFlight)
    }

    func testAProbeOrALoopReserveAlsoCountsAsInFlight() async throws {
        try write(reserve(nil, "r-1", at: "2026-12-03T11:55:00.000Z"))
        let snap = await snapshot()
        XCTAssertTrue(snap.inFlight)
    }

    // MARK: Needs you

    private func waiting(_ id: String = "t-a", at ts: String = "2026-12-03T11:00:00.000Z") -> String {
        run(id, "r-" + id, at: ts, result: "needs_approval")
    }

    func testAWaitingTaskNeedsYou() async throws {
        try write(waiting(), run("t-b", "r-b"))
        let snap = await snapshot()
        XCTAssertEqual(snap.tasks.filter(\.needsYou).map(\.id), ["t-a"])
        XCTAssertEqual(snap.tasks.first { $0.id == "t-a" }?.state, .waiting)
    }

    func testALaterRunRowClearsIt() async throws {
        try write(waiting(), run("t-a", "r-2", at: "2026-12-03T11:30:00.000Z", result: "changed"))
        let snap = await snapshot()
        XCTAssertFalse(snap.tasks[0].needsYou)
        XCTAssertEqual(snap.tasks[0].state, .changed)
    }

    func testALaterReserveClearsItBecauseTheApprovedRunIsWorking() async throws {
        try write(waiting(), reserve("t-a", "r-2", at: "2026-12-03T11:30:00.000Z"))
        let snap = await snapshot()
        XCTAssertEqual(snap.tasks[0].state, .waiting)
        XCTAssertFalse(snap.tasks[0].needsYou)
    }

    func testADismissalClearsIt() async throws {
        try write(waiting())
        let snap = await snapshot(dismissed: ["t-a"])
        XCTAssertFalse(snap.tasks[0].needsYou)
        XCTAssertEqual(snap.tasks.count, 1, "a dismissed task stays in the list")
    }

    func testFourteenDaysClearIt() async throws {
        try write(waiting(at: "2026-11-20T12:00:00.000Z"))
        var snap = await snapshot(at: crewDate("2026-12-04T11:59:00.000Z"))
        XCTAssertTrue(snap.tasks[0].needsYou)
        snap = await snapshot(at: crewDate("2026-12-04T12:01:00.000Z"))
        XCTAssertFalse(snap.tasks[0].needsYou)
    }

    func testTheListHasFortyRowsAndKeepsTheOldTaskThatNeedsYou() async throws {
        var rows = [waiting("t-wait", at: "2026-12-01T09:00:00.000Z")]
        for i in 0..<45 {
            rows.append(run("t-\(i)", "r-\(i)", at: String(format: "2026-12-03T10:%02d:00.000Z", i)))
        }
        try rows.joined().write(to: ledger, atomically: true, encoding: .utf8)
        let snap = await snapshot()
        XCTAssertEqual(CrewHistory.rowLimit, 40)
        XCTAssertEqual(snap.tasks.count, 40)
        XCTAssertTrue(snap.tasks.contains { $0.id == "t-wait" && $0.needsYou })
        XCTAssertEqual(snap.tasks.first?.id, "t-44", "newest first")
        XCTAssertEqual(snap.tasks.last?.id, "t-wait", "the oldest, kept because it needs you")
        XCTAssertEqual(snap.tasks.map(\.id).filter { $0 != "t-wait" }, (6...44).reversed().map { "t-\($0)" })
    }

    // MARK: Files of a task

    private func plan(_ title: String = "Fix chord latency") -> String {
        "# Plan: \(title) (t-a)\n\n## Goal\nCut latency.\nSecond line.\n\n## Open question\nWarm on launch?\n\n## Steps\n1. One\n"
    }

    private func record(_ run: String, task: String = "Fix the chord\nlatency on cold start", pr: String? = "https://github.com/o/r/pull/101",
                        extra: [String: Any] = [:]) -> Data {
        var object: [String: Any] = [
            "v": 1, "run_id": run, "task_id": "t-a", "ts": "2026-12-03T11:00:00.000Z", "agent": "lead", "model": "opus",
            "effort": "high", "task": task, "result": "I warmed the model.", "truncated": false,
            "crew_result": "changed", "outcome": "ok", "branch": "feature/chord-warm", "pr": pr as Any? ?? NSNull(),
            "files": [["path": "ChordRouter.swift", "added": 34, "removed": 6] as [String: Any],
                      ["path": "ChordTests.swift", "added": 21, "removed": 0] as [String: Any]],
            "untracked": 1]
        for (key, value) in extra { object[key] = value }
        return try! JSONSerialization.data(withJSONObject: object)
    }

    func testTheRecordOfTheLastRunGivesTextBranchPullRequestAndFiles() async throws {
        try write(run("t-a", "r-1"))
        try record("r-1").write(to: folder("t-a").appendingPathComponent("run-r-1.json"))
        let task = await snapshot().tasks[0]
        XCTAssertEqual(task.title, "Fix the chord")
        let saved = try XCTUnwrap(task.record)
        XCTAssertEqual(saved.result, "I warmed the model.")
        XCTAssertEqual(saved.branch, "feature/chord-warm")
        XCTAssertEqual(saved.pr, "https://github.com/o/r/pull/101")
        XCTAssertEqual(saved.files, [.init(path: "ChordRouter.swift", added: 34, removed: 6),
                                     .init(path: "ChordTests.swift", added: 21, removed: 0)])
        XCTAssertEqual(saved.untracked, 1)
    }

    func testARecordOfAnotherRunIsNotShown() async throws {
        try write(run("t-a", "r-2"))
        try record("r-1").write(to: folder("t-a").appendingPathComponent("run-r-1.json"))
        let task = await snapshot().tasks[0]
        XCTAssertNil(task.record)
        XCTAssertEqual(task.title, "t-a")
    }

    func testARecordIsCheckedAtTheTrustBoundary() throws {
        XCTAssertNil(CrewRunRecord(data: record("r-1", pr: "http://github.com/o/r/pull/1")).flatMap(\.pr))
        XCTAssertNil(CrewRunRecord(data: record("r-1", pr: "javascript:alert(1)")).flatMap(\.pr))
        XCTAssertNil(CrewRunRecord(data: record("r-1", pr: "https://x/" + String(repeating: "a", count: 200))).flatMap(\.pr))
        // The button opens this link and the agent wrote it: only a pull request on github.com counts.
        for link in ["https://evil.example/phish", "https://github.com.evil.example/o/r/pull/1", "https://github.com/o/r/issues/1",
                     "https://github.com/o/r/pull/1/files", "https://github.com/o/r/pull/1\n", "https://github.com/o/r/pull/",
                     "https://github.com/o/r/pull/1 x", "https://github.com/o/r/pull/" + String(repeating: "9", count: 200)] {
            XCTAssertNil(CrewRunRecord(data: record("r-1", pr: link)).flatMap(\.pr), link)
        }
        XCTAssertNil(CrewRunRecord(data: record("r-1", extra: ["v": 2])))
        XCTAssertNil(CrewRunRecord(data: Data("[]".utf8)))
        let long = try XCTUnwrap(CrewRunRecord(data: record("r-1", task: String(repeating: "x", count: 9000),
                                                           extra: ["result": String(repeating: "y", count: 20000),
                                                                   "files": NSNull(), "branch": ""])))
        XCTAssertEqual(long.task.count, 4096)
        XCTAssertEqual(long.result.count, 8192)
        XCTAssertNil(long.files, "outside a git repository")
        XCTAssertNil(long.branch)
        let many = try XCTUnwrap(CrewRunRecord(data: record("r-1", extra: [
            "files": (0..<50).map { ["path": "f\($0)", "added": 1, "removed": 1] as [String: Any] }])))
        XCTAssertEqual(many.files?.count, 30)
    }

    /// A record as `crew run` of the kit writes it (WP1, 2026-12-03), with a diff of nothing.
    func testARecordFromTheKitDecodes() throws {
        let text = """
        {"v": 1, "run_id": "r-20261203-100000-abcd", "task_id": "t-20261203-1000-abcd", "ts": "2026-12-03T15:56:53.530Z",
         "agent": "lead", "model": "opus", "effort": "high", "task": "task line one\\nline two",
         "result": "I did it.\\n{\\"crew_result\\":\\"changed\\",\\"branch\\":\\"feature/x\\"}", "truncated": false,
         "crew_result": "changed", "outcome": "ok", "branch": "feature/x", "pr": null, "files": [], "untracked": 1}
        """
        let saved = try XCTUnwrap(CrewRunRecord(data: Data(text.utf8)))
        XCTAssertEqual(saved.task, "task line one\nline two")
        XCTAssertEqual(saved.result, "I did it.", "the crew_result line is not part of the answer")
        XCTAssertEqual(saved.branch, "feature/x")
        XCTAssertNil(saved.pr)
        XCTAssertEqual(saved.files, [])
        XCTAssertEqual(saved.untracked, 1)
    }

    func testARunIDThatIsAPathIsNeverRead() async throws {
        try write(run("t-a", "../../../tmp/x"))
        let task = await snapshot().tasks[0]
        XCTAssertNil(task.record)
    }

    func testThePlanGivesTheTitleWhenThereIsNoRecord() async throws {
        try write(waiting())
        let dir = try folder("t-a")
        try plan().write(to: dir.appendingPathComponent("plan.md"), atomically: true, encoding: .utf8)
        try Data("{\"gate_tags\":[\"privacy\"],\"parts\":{\"1\":{\"advisers\":[\"pm\"]}}}".utf8)
            .write(to: dir.appendingPathComponent("route.json"))
        let task = await snapshot().tasks[0]
        XCTAssertEqual(task.title, "Fix chord latency")
        XCTAssertEqual(task.plan?.question, "Warm on launch?")
        XCTAssertEqual(task.plan?.gates, ["privacy"])
        XCTAssertEqual(task.plan?.advisers, ["pm"])
    }

    func testTheGoalThenTheIDGiveTheTitleWhenThePlanHasNone() async throws {
        try write(waiting("t-a"), waiting("t-b"))
        try "## Goal\nAppend one line.\nMore.\n".write(
            to: folder("t-a").appendingPathComponent("plan.md"), atomically: true, encoding: .utf8)
        let snap = await snapshot()
        XCTAssertEqual(snap.tasks.first { $0.id == "t-a" }?.title, "Append one line.")
        XCTAssertEqual(snap.tasks.first { $0.id == "t-b" }?.title, "t-b")
        XCTAssertNil(snap.tasks.first { $0.id == "t-b" }?.plan)
    }

    // MARK: Reading again

    func testANewRowShowsOnTheNextRead() async throws {
        try write(run("t-a", "r-1"))
        var snap = await snapshot()
        XCTAssertEqual(snap.tasks.count, 1)
        try append(run("t-b", "r-2", at: "2026-12-03T11:30:00.000Z"))
        snap = await snapshot()
        XCTAssertEqual(snap.tasks.map(\.id), ["t-b", "t-a"])
    }

    func testTheRecordThatTheKitWritesAfterTheRowShowsOnTheNextRead() async throws {
        try write(run("t-a", "r-1"))
        var task = await snapshot().tasks[0]
        XCTAssertNil(task.record)
        try record("r-1").write(to: folder("t-a").appendingPathComponent("run-r-1.json"))
        task = await snapshot().tasks[0]
        XCTAssertEqual(task.record?.result, "I warmed the model.")
    }

    func testAnUnchangedLedgerIsNotParsedAgain() async throws {
        try write(run("t-a", "r-1"))
        let first = await snapshot()
        let second = await snapshot()
        let count = await history.parseCount
        let fills = await history.fillCount
        XCTAssertEqual(first, second)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(fills, 1, "a read of an unchanged ledger fills nothing again")
        try append(run("t-b", "r-2"))
        _ = await snapshot()
        let after = await history.parseCount
        XCTAssertEqual(after, 2)
    }

    func testDismissingAndTheClockApplyWithoutAReread() async throws {
        try write(waiting())
        var snap = await snapshot()
        XCTAssertTrue(snap.tasks[0].needsYou)
        snap = await snapshot(dismissed: ["t-a"])
        XCTAssertFalse(snap.tasks[0].needsYou)
        snap = await snapshot()
        XCTAssertTrue(snap.tasks[0].needsYou)
        let count = await history.parseCount
        XCTAssertEqual(count, 1, "a dismissal and the clock need no read")
    }

    // MARK: The fill is carried across reads

    private func recordFile(_ run: String, task id: String, result: String = "I warmed the model.") throws {
        try record(run, extra: ["task_id": id, "result": result])
            .write(to: folder(id).appendingPathComponent("run-\(run).json"))
    }

    /// 40 rows would cost about 120 file reads at each change of the ledger. A task that had its record and
    /// still has its last run keeps its fill, so a new row reads the files of the new task only.
    func testANewRowReadsTheFilesOfTheNewTaskOnly() async throws {
        try write(run("t-a", "r-1"), run("t-b", "r-2"))
        try recordFile("r-1", task: "t-a")
        try recordFile("r-2", task: "t-b")
        _ = await snapshot()
        var fills = await history.fillCount
        XCTAssertEqual(fills, 2)

        try append(run("t-c", "r-3", at: "2026-12-03T11:30:00.000Z"))
        let snap = await snapshot()
        let parses = await history.parseCount
        fills = await history.fillCount
        XCTAssertEqual(parses, 2, "the ledger changed")
        XCTAssertEqual(fills, 3, "only t-c was read")
        XCTAssertEqual(Set(snap.tasks.map(\.id)), ["t-a", "t-b", "t-c"])
        for id in ["t-a", "t-b"] {
            let task = try XCTUnwrap(snap.tasks.first { $0.id == id })
            XCTAssertEqual(task.record?.result, "I warmed the model.", id)
            XCTAssertEqual(task.title, "Fix the chord", id)
        }
    }

    /// The kit writes a record after its ledger row. A task with no record is read again at the next parse, so
    /// the late record shows.
    func testARecordThatCameAfterItsRowShowsWhenALaterRowForcesAParse() async throws {
        try write(run("t-a", "r-1"))
        var snap = await snapshot()
        XCTAssertNil(snap.tasks[0].record)
        try recordFile("r-1", task: "t-a")
        try append(run("t-b", "r-2", at: "2026-12-03T11:30:00.000Z"))
        snap = await snapshot()
        XCTAssertEqual(snap.tasks.first { $0.id == "t-a" }?.record?.result, "I warmed the model.")
        let fills = await history.fillCount
        XCTAssertEqual(fills, 3, "t-a twice, as it had no record, and t-b once")
    }

    func testANewRunOfATaskReadsItsNewRecordAndPlan() async throws {
        try write(waiting("t-a"))
        try recordFile("r-t-a", task: "t-a", result: "Plan.")
        try plan("First title").write(to: folder("t-a").appendingPathComponent("plan.md"), atomically: true, encoding: .utf8)
        var snap = await snapshot()
        XCTAssertEqual(snap.tasks[0].record?.result, "Plan.")
        XCTAssertEqual(snap.tasks[0].plan?.question, "Warm on launch?")

        try recordFile("r-2", task: "t-a", result: "Done.")
        try append(run("t-a", "r-2", at: "2026-12-03T11:30:00.000Z"))
        snap = await snapshot()
        XCTAssertEqual(snap.tasks[0].runID, "r-2")
        XCTAssertEqual(snap.tasks[0].record?.result, "Done.", "the fill of the old run is not carried")
    }

    func testADismissalAndTheClockStillApplyToATaskThatIsCarried() async throws {
        try write(waiting("t-a"), run("t-b", "r-2"))
        try recordFile("r-t-a", task: "t-a")
        _ = await snapshot()
        try append(run("t-c", "r-3", at: "2026-12-03T11:30:00.000Z"))
        var snap = await snapshot()
        XCTAssertTrue(try XCTUnwrap(snap.tasks.first { $0.id == "t-a" }).needsYou)
        snap = await snapshot(dismissed: ["t-a"])
        XCTAssertFalse(try XCTUnwrap(snap.tasks.first { $0.id == "t-a" }).needsYou)
    }

    // MARK: The branch is one plain ref name

    func testABranchIsOnePlainRefNameOrNone() throws {
        let good = ["feature/chord-warm", "fix/a.b_c-1", "release/1.4.1", "main", String(repeating: "a", count: 100)]
        for name in good {
            XCTAssertEqual(CrewRunRecord(data: record("r-1", extra: ["branch": name]))?.branch, name, name)
            XCTAssertEqual(CrewRunRecord.safeBranch(name), name, name)
        }
        let bad = ["", "-rf", "--upload-pack=x", "a..b", "feature/x\n", "feature/x\u{0}", "a b", "a;rm -rf ~", "$(id)",
                   "`id`", "a'b", "a\"b", "a|b", "caf\u{E9}", String(repeating: "a", count: 101)]
        for name in bad {
            XCTAssertNil(CrewRunRecord(data: record("r-1", extra: ["branch": name]))?.branch, name.debugDescription)
            XCTAssertNil(CrewRunRecord.safeBranch(name), name.debugDescription)
        }
        XCTAssertNil(CrewRunRecord(data: record("r-1", extra: ["branch": NSNull()]))?.branch)
        XCTAssertNotNil(CrewRunRecord(data: record("r-1", extra: ["branch": "-rf"])), "the record stays, without a branch")
    }
}
