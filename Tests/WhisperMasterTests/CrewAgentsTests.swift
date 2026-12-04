import Observation
import XCTest

@testable import WhisperMaster

@MainActor
final class CrewAgentsTests: XCTestCase {
    private var home: URL!
    private var project: URL!
    private var events: URL { home.appendingPathComponent("events.jsonl") }
    private var clock = crewDate("2026-11-27T14:00:00.000Z")
    private var crew: CrewAgents!

    override func setUpWithError() throws {
        home = try CrewTestFiles.makeFolder()
        project = try CrewTestFiles.makeFolder()
        try crewWriteRoster(
            project,
            agents: """
            {"id":"lead","role":"lead","name":"Atlas"},
            {"id":"pm","role":"pm","name":"Maya"},
            {"id":"c-input","role":"component","name":"Tapper"},
            {"id":"scout","role":"helper","name":"Scout"}
            """)
        clock = crewDate("2026-11-27T14:00:00.000Z")
        crew = CrewAgents(crewHome: home, now: { [unowned self] in self.clock })
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: home)
        try? FileManager.default.removeItem(at: project)
    }

    private func emit(_ event: String, _ agent: String, kind: String? = nil) throws {
        let second = Int(clock.timeIntervalSince(crewDate("2026-11-27T14:00:00.000Z")))
        try CrewTestFiles.append(
            CrewTestFiles.line(event, agent: agent, project: project.path, second: second, kind: kind), to: events)
    }

    private func advance(_ seconds: TimeInterval) async {
        clock = clock.addingTimeInterval(seconds)
        await crew.step()
    }

    private func ids() -> [String] { crew.items.map { $0.id.components(separatedBy: "/").last ?? "" } }

    // MARK: Basics

    func testDormantUntilStepped() {
        XCTAssertTrue(crew.items.isEmpty)
        XCTAssertFalse(crew.isAvailable)
        XCTAssertFalse(crew.isActive)
    }

    func testIsAvailableWhenTheEventsFileExists() async throws {
        await crew.step()
        XCTAssertFalse(crew.isAvailable)
        try emit("prompt", "lead")
        await crew.step()
        XCTAssertTrue(crew.isAvailable)
    }

    func testCrewHomeFromEnvironment() {
        let moved = CrewAgents.defaultHome(environment: ["CREW_HOME": "/tmp/somewhere-else"])
        XCTAssertEqual(moved.path, "/tmp/somewhere-else")
        XCTAssertTrue(CrewAgents.defaultHome(environment: [:]).path.hasSuffix("/.crew"))
        XCTAssertTrue(CrewAgents.defaultHome(environment: ["CREW_HOME": ""]).path.hasSuffix("/.crew"))
    }

    // MARK: Visibility

    func testLeadAndBusyAgentsShowWhileActive() async throws {
        try emit("prompt", "lead")
        try emit("tool.start", "c-input", kind: "test")
        await crew.step()
        XCTAssertTrue(crew.isActive)
        XCTAssertEqual(Set(ids()), ["lead", "c-input"])
        XCTAssertEqual(crew.items.first { $0.id.hasSuffix("/c-input") }?.detail, "tests")
    }

    func testIdleAgentIsHiddenButTheLeadStaysWhileActive() async throws {
        try emit("prompt", "lead")
        try emit("turn.end", "pm")
        await crew.step()
        XCTAssertEqual(Set(ids()), ["lead", "pm"])
        // The pm finished 10 s ago and is idle. The lead still thinks, so the rail stays.
        await advance(10)
        XCTAssertTrue(crew.isActive)
        XCTAssertEqual(ids(), ["lead"])
    }

    func testLeadStaysWhileItIsIdleInsideTheHold() async throws {
        try emit("turn.end", "lead")
        await crew.step()
        XCTAssertEqual(ids(), ["lead"])
        await advance(10)  // done -> idle
        XCTAssertTrue(crew.isActive, "inside the 60 s hold")
        XCTAssertEqual(ids(), ["lead"])
        await advance(49)
        XCTAssertEqual(ids(), ["lead"])
    }

    func testItemsAreEmptyAfterTheHold() async throws {
        try emit("turn.end", "lead")
        await crew.step()  // done at t0, busy
        await advance(10)  // idle. last busy moment was the first step at t0.
        await advance(49)  // t = 59 s
        XCTAssertTrue(crew.isActive)
        await advance(1)  // t = 60 s
        XCTAssertFalse(crew.isActive)
        XCTAssertTrue(crew.items.isEmpty)
    }

    func testNotInTheRosterIsStillShownWhileBusy() async throws {
        try emit("prompt", "stranger")
        await crew.step()
        XCTAssertEqual(Set(ids()), ["lead", "stranger"])
    }

    func testLeadShowsWhenOnlyAComponentHasEvents() async throws {
        // Spec 12.4: the lead of each project with any key shows while the rail is visible.
        try emit("tool.start", "c-input", kind: "test")
        await crew.step()
        XCTAssertEqual(Set(ids()), ["lead", "c-input"])
        XCTAssertEqual(crew.items.first { $0.id.hasSuffix("/lead") }?.state, .idle)
        XCTAssertEqual(crew.items.first { $0.id.hasSuffix("/lead") }?.identity.name, "Atlas")
    }

    func testHelperNeverShows() async throws {
        try emit("prompt", "scout")
        await crew.step()
        XCTAssertTrue(crew.items.isEmpty)
        XCTAssertFalse(crew.isActive)
    }

    func testShowLeadWhenIdleKeepsLeadsAfterTheHold() async throws {
        crew.showLeadWhenIdle = true
        try emit("turn.end", "lead")
        try emit("turn.end", "pm")
        await crew.step()
        await advance(10)
        await advance(120)
        XCTAssertFalse(crew.isActive)
        XCTAssertEqual(ids(), ["lead"])
        XCTAssertEqual(crew.items.first?.state, .idle)
    }

    func testShowLeadWhenIdleTurnedOnLaterPublishesAtOnce() async throws {
        try emit("turn.end", "lead")
        await crew.step()
        await advance(10)
        await advance(120)
        XCTAssertTrue(crew.items.isEmpty)
        crew.showLeadWhenIdle = true
        XCTAssertEqual(ids(), ["lead"])
        crew.showLeadWhenIdle = false
        XCTAssertTrue(crew.items.isEmpty)
    }

    func testRailComesBackOnTheNextEvent() async throws {
        try emit("turn.end", "lead")
        await crew.step()
        await advance(200)
        XCTAssertTrue(crew.items.isEmpty)
        try emit("prompt", "lead")
        await crew.step()
        XCTAssertTrue(crew.isActive)
        XCTAssertEqual(ids(), ["lead"])
    }

    func testNeedsYouForWaitingAndError() async throws {
        try emit("prompt", "lead")
        await crew.step()
        XCTAssertFalse(crew.needsYou)
        try emit("needs.input", "pm")
        await crew.step()
        XCTAssertTrue(crew.needsYou)
        try emit("prompt", "pm")
        await crew.step()
        XCTAssertFalse(crew.needsYou)
        try emit("turn.fail", "pm")
        await crew.step()
        XCTAssertTrue(crew.needsYou)
    }

    func testOldHistoryAtLaunchDoesNotShowTheRail() async throws {
        try emit("tool.start", "lead", kind: "test")
        clock = clock.addingTimeInterval(7 * 3600)
        await crew.step()
        XCTAssertFalse(crew.isActive)
        XCTAssertTrue(crew.items.isEmpty)
    }

    // MARK: STOP

    func testStopAllWritesTheStopFile() throws {
        crew.stopAll()
        let text = try String(contentsOf: home.appendingPathComponent("STOP"), encoding: .utf8)
        XCTAssertEqual(text, "stopped 2026-11-27T14:00:00.000Z app\n")
    }

    func testStopFilePutsEveryAgentToSleepOnTheNextStep() async throws {
        crew.showLeadWhenIdle = true
        try emit("tool.start", "lead", kind: "test")
        try emit("prompt", "pm")
        await crew.step()
        XCTAssertEqual(crew.items.first { $0.id.hasSuffix("/lead") }?.state, .working)
        crew.stopAll()
        await advance(1)
        XCTAssertEqual(crew.items.map(\.state), [.asleep])
    }

    func testStopAllCreatesTheFolder() throws {
        let missing = home.appendingPathComponent("nested/crew")
        let other = CrewAgents(crewHome: missing, now: { Date() })
        other.stopAll()
        XCTAssertTrue(FileManager.default.fileExists(atPath: missing.appendingPathComponent("STOP").path))
    }

    // MARK: Lifecycle and snapshots

    func testStopClearsEverything() async throws {
        try emit("prompt", "lead")
        await crew.step()
        XCTAssertFalse(crew.items.isEmpty)
        crew.stop()
        XCTAssertTrue(crew.items.isEmpty)
        XCTAssertFalse(crew.isActive)
        XCTAssertFalse(crew.isAvailable)
    }

    func testRestartAfterStopReplaysRecentHistory() async throws {
        try emit("prompt", "lead")
        try emit("tool.start", "c-input", kind: "test")
        await crew.step()
        crew.stop()
        // No new event after the stop: a restart must still show both agents.
        await crew.step()
        XCTAssertEqual(Set(ids()), ["lead", "c-input"])
    }

    func testStepGivesTheMainActorBackWhileItReadsFiles() async throws {
        try emit("prompt", "lead")
        let pass = Task { await crew.step() }
        await Task.yield()
        // The step runs first. It must wait for the file reads off the main actor,
        // so this line runs before the step applies anything.
        XCTAssertTrue(crew.items.isEmpty, "step() read the files on the main actor")
        await pass.value
        XCTAssertEqual(ids(), ["lead"])
    }

    // MARK: Pinned and known projects, tally

    /// A project folder outside the scratch paths, which `CrewAgents` skips as kit tests.
    private func makeRealProject() throws -> URL {
        let caches = try FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let url = caches.appendingPathComponent("crew-agents-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try XCTSkipIf(CrewAgents.isScratch(url.path), "the caches folder is a scratch path here")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func emitAt(_ event: String, _ agent: String, project folder: URL? = nil, second: Int = 0,
                        kind: String? = nil) throws {
        try CrewTestFiles.append(
            CrewTestFiles.line(event, agent: agent, project: (folder ?? project).path, second: second, kind: kind),
            to: events)
    }

    func testAPinnedProjectGivesATeamWithNoEvents() async throws {
        crew.pinnedProject = project.path
        XCTAssertEqual(crew.project, project.path, "at once, before a step")
        await crew.step()
        XCTAssertEqual(crew.project, project.path)
        XCTAssertEqual(crew.team.first?.identity.name, "Atlas", "the lead is first")
        XCTAssertEqual(Set(crew.team.map(\.identity.name)), ["Atlas", "Maya", "Tapper"], "the helper is left out")
        XCTAssertTrue(crew.team.allSatisfy { $0.state == .idle })
        XCTAssertTrue(crew.items.isEmpty, "the rail stays dark")
    }

    func testAPinnedProjectWinsOverTheNewestEvent() async throws {
        let other = try makeRealProject()
        try crewWriteRoster(other, agents: #"{"id":"lead","role":"lead","name":"Orion"}"#)
        try emitAt("prompt", "lead", project: other)
        await crew.step()
        XCTAssertEqual(crew.project, other.path)
        crew.pinnedProject = project.path
        await crew.step()
        XCTAssertEqual(crew.project, project.path)
        XCTAssertEqual(crew.team.first?.identity.name, "Atlas")
    }

    func testStopKeepsTheProjectThatWasPinned() async throws {
        crew.pinnedProject = project.path
        await crew.step()
        crew.stop()
        XCTAssertEqual(crew.project, project.path)
        XCTAssertTrue(crew.team.isEmpty)
        await crew.step()
        XCTAssertEqual(crew.team.first?.identity.name, "Atlas")
        crew.pinnedProject = nil
        crew.stop()
        XCTAssertNil(crew.project)
    }

    func testKnownProjectsComeNewestFirstAndSkipTestsAndProjectsWithNoLead() async throws {
        let older = try makeRealProject()
        let newer = try makeRealProject()
        let leadless = try makeRealProject()
        try crewWriteRoster(older, agents: #"{"id":"lead","role":"lead"}"#)
        try crewWriteRoster(newer, agents: #"{"id":"lead","role":"lead"}"#)
        try crewWriteRoster(leadless, agents: #"{"id":"pm","role":"pm"}"#)
        try emitAt("prompt", "lead", project: older, second: 1)
        try emitAt("prompt", "lead", project: newer, second: 5)
        try emitAt("prompt", "pm", project: leadless, second: 9)
        try emitAt("prompt", "lead")  // the scratch project of this test
        await crew.step()
        XCTAssertEqual(crew.knownProjects, [newer.path, older.path])
    }

    func testKnownProjectsSurviveTheSixHourRemovalOfTheirEvents() async throws {
        let real = try makeRealProject()
        try crewWriteRoster(real, agents: #"{"id":"lead","role":"lead","name":"Orion"}"#)
        try emitAt("prompt", "lead", project: real)
        await crew.step()
        XCTAssertEqual(crew.project, real.path)
        await advance(7 * 3600)
        XCTAssertNil(crew.project, "the reducer dropped the entry, so no event names a project")
        XCTAssertEqual(crew.knownProjects, [real.path])
        await advance(60)
        XCTAssertEqual(crew.knownProjects, [real.path])
    }

    func testKnownProjectsAreCappedAtEight() async throws {
        for second in 0..<10 {
            let real = try makeRealProject()
            try crewWriteRoster(real, agents: #"{"id":"lead","role":"lead"}"#)
            try emitAt("prompt", "lead", project: real, second: second)
        }
        await crew.step()
        XCTAssertEqual(crew.knownProjects.count, CrewAgents.knownLimit)
    }

    func testTheTallyCountsTheRunOfTheChosenProject() async throws {
        crew.pinnedProject = project.path
        try emitAt("run.start", "lead", second: 0)
        try emitAt("tool.start", "c-input", second: 1, kind: "edit")
        try emitAt("tool.start", "c-input", second: 2, kind: "edit")
        try emitAt("tool.start", "c-input", second: 3, kind: "test")
        try emitAt("huddle.start", "lead", second: 4)
        try emitAt("guard.deny", "pm", second: 5)
        await crew.step()
        XCTAssertEqual(crew.tally, CrewRunTally(edits: 2, tests: 1, huddles: 1, blocked: 1))
        // A new run starts the count again.
        try emitAt("run.start", "lead", second: 6)
        try emitAt("tool.start", "c-input", second: 7, kind: "build")
        await crew.step()
        XCTAssertEqual(crew.tally, CrewRunTally(edits: 0, tests: 1, huddles: 0, blocked: 0))
    }

    func testTheTallyOfAnotherProjectIsNotShown() async throws {
        let other = try makeRealProject()
        try crewWriteRoster(other, agents: #"{"id":"lead","role":"lead"}"#)
        crew.pinnedProject = project.path
        try emitAt("tool.start", "lead", project: other, second: 1, kind: "edit")
        try emitAt("tool.start", "lead", second: 2, kind: "test")
        await crew.step()
        XCTAssertEqual(crew.tally, CrewRunTally(edits: 0, tests: 1, huddles: 0, blocked: 0))
        crew.pinnedProject = other.path
        await crew.step()
        XCTAssertEqual(crew.tally, CrewRunTally(edits: 1, tests: 0, huddles: 0, blocked: 0))
    }

    func testStopClearsTheTallyAndTheKnownProjects() async throws {
        let real = try makeRealProject()
        try crewWriteRoster(real, agents: #"{"id":"lead","role":"lead"}"#)
        try emitAt("tool.start", "lead", project: real, kind: "edit")
        await crew.step()
        XCTAssertEqual(crew.knownProjects, [real.path])
        XCTAssertEqual(crew.tally.edits, 1)
        crew.stop()
        XCTAssertTrue(crew.knownProjects.isEmpty)
        XCTAssertEqual(crew.tally, CrewRunTally())
    }

    // MARK: Trace

    func testTheTraceFollowsTheRunOfTheChosenProject() async throws {
        let base = crewDate("2026-11-27T14:00:00.000Z")
        crew.pinnedProject = project.path
        try emitAt("run.start", "lead", second: 0)
        try emitAt("tool.start", "c-input", second: 1, kind: "edit")
        try emitAt("tool.start", "c-input", second: 2, kind: "edit")
        try emitAt("tool.start", "lead", second: 9, kind: "read")
        try emitAt("tool.end", "lead", second: 12)
        await crew.step()
        XCTAssertEqual(crew.trace.start, base)
        XCTAssertEqual(crew.trace.marks.map(\.agent), ["c-input", "lead"])
        XCTAssertEqual(crew.trace.marks.map(\.kind), [.edit, .read])
        XCTAssertEqual(crew.trace.lastAt, base.addingTimeInterval(12), "a tool end moves the last event and adds no mark")
        // A new run starts the trace again.
        try emitAt("run.start", "lead", second: 20)
        await crew.step()
        XCTAssertTrue(crew.trace.marks.isEmpty)
        XCTAssertEqual(crew.trace.start, base.addingTimeInterval(20))
    }

    func testTheTraceOfAnotherProjectIsNotShown() async throws {
        let other = try makeRealProject()
        try crewWriteRoster(other, agents: #"{"id":"lead","role":"lead"}"#)
        crew.pinnedProject = project.path
        try emitAt("tool.start", "lead", project: other, second: 1, kind: "edit")
        try emitAt("tool.start", "c-input", second: 2, kind: "test")
        await crew.step()
        XCTAssertEqual(crew.trace.marks.map(\.kind), [.test])
        crew.pinnedProject = other.path
        await crew.step()
        XCTAssertEqual(crew.trace.marks.map(\.kind), [.edit])
    }

    func testTheTraceSkipsAKitTestProjectThatIsNotPinned() async throws {
        let real = try makeRealProject()
        try crewWriteRoster(real, agents: #"{"id":"lead","role":"lead"}"#)
        crew.pinnedProject = real.path
        // The scratch project's events arrive while another project is pinned: they leave no trace.
        try emitAt("tool.start", "c-input", second: 1, kind: "edit")
        await crew.step()
        crew.pinnedProject = project.path
        await crew.step()
        XCTAssertTrue(crew.trace.marks.isEmpty)
        XCTAssertNil(crew.trace.lastAt)
    }

    func testStopClearsTheTrace() async throws {
        let real = try makeRealProject()
        try crewWriteRoster(real, agents: #"{"id":"lead","role":"lead"}"#)
        try emitAt("tool.start", "lead", project: real, kind: "edit")
        await crew.step()
        XCTAssertEqual(crew.trace.marks.count, 1)
        crew.stop()
        XCTAssertEqual(crew.trace, CrewTrace())
    }

    func testEqualValuesPublishNothing() async throws {
        let real = try makeRealProject()
        try crewWriteRoster(real, agents: #"{"id":"lead","role":"lead"}"#)
        crew.pinnedProject = real.path
        try emitAt("run.start", "lead", project: real)
        try emitAt("tool.start", "lead", project: real, second: 1, kind: "edit")
        await crew.step()
        let fired = ChangeFlag()
        withObservationTracking {
            _ = crew.project
            _ = crew.team
            _ = crew.knownProjects
            _ = crew.tally
            _ = crew.trace
            _ = crew.items
            _ = crew.isActive
            _ = crew.needsYou
        } onChange: { fired.set() }
        await crew.step()
        await crew.step()
        XCTAssertFalse(fired.isSet, "a step with nothing new must not publish")
        try emitAt("tool.start", "lead", project: real, second: 2, kind: "edit")
        await crew.step()
        XCTAssertTrue(fired.isSet, "and a real change must")
    }

    func testSeedForSnapshot() {
        let item = AgentRailItem(
            id: "/p/lead", identity: AgentFaceIdentity(name: "Atlas", role: .lead), state: .waiting)
        crew.seedForSnapshot([item])
        XCTAssertEqual(crew.items, [item])
        XCTAssertTrue(crew.isActive)
        XCTAssertTrue(crew.isAvailable)
        XCTAssertTrue(crew.needsYou)
    }
}

/// Set from the `@Sendable` change callback of `withObservationTracking`.
private final class ChangeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
