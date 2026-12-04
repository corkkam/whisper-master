import XCTest

@testable import WhisperMaster

/// What a run did and when: the marks, their merge and caps, the axis and the lanes. All pure.
final class CrewTraceTests: XCTestCase {
    private let t0 = crewDate("2026-12-04T10:00:00.000Z")

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    private func event(
        _ name: String, _ seconds: TimeInterval, _ agent: String = "lead", kind: String? = nil,
        agents: [String] = [], note: String? = nil
    ) -> CrewEvent {
        CrewEvent(ts: at(seconds), event: name, agent: agent, project: "/p", kind: kind, note: note, agents: agents)
    }

    private func trace(_ events: [CrewEvent]) -> CrewTrace {
        var made = CrewTrace()
        for one in events { made.apply(one) }
        return made
    }

    // MARK: The kind of an event

    func testTheKindMap() {
        XCTAssertEqual(CrewTrace.Kind(event: event("tool.start", 0, kind: "edit")), .edit)
        XCTAssertEqual(CrewTrace.Kind(event: event("tool.start", 0, kind: "test")), .test)
        XCTAssertEqual(CrewTrace.Kind(event: event("tool.start", 0, kind: "build")), .test)
        XCTAssertEqual(CrewTrace.Kind(event: event("tool.start", 0, kind: "read")), .read)
        XCTAssertEqual(CrewTrace.Kind(event: event("tool.start", 0, kind: "search")), .read)
        XCTAssertEqual(CrewTrace.Kind(event: event("huddle.start", 0)), .huddle)
        XCTAssertEqual(CrewTrace.Kind(event: event("huddle.round", 0)), .huddle)
        XCTAssertEqual(CrewTrace.Kind(event: event("guard.deny", 0)), .blocked)
        for other in [
            event("tool.start", 0, kind: "git"), event("tool.start", 0, kind: "web"), event("tool.start", 0),
            event("tool.end", 0, kind: "edit"), event("tool.fail", 0, kind: "test"), event("prompt", 0),
            event("turn.end", 0), event("huddle.end", 0), event("run.start", 0),
        ] {
            XCTAssertNil(CrewTrace.Kind(event: other), other.event + " " + (other.kind ?? "-"))
        }
    }

    /// The counters and the marks read one map, so a counter never disagrees with its mark.
    func testTheTallyAndTheTraceShareOneKindFunction() {
        let events = [
            event("run.start", 0), event("tool.start", 1, kind: "edit"), event("tool.start", 2, kind: "edit"),
            event("tool.start", 3, kind: "test"), event("tool.start", 4, kind: "build"), event("tool.start", 5, kind: "read"),
            event("huddle.start", 6), event("huddle.round", 7), event("guard.deny", 8), event("tool.end", 9, kind: "edit"),
        ]
        var tally = CrewRunTally()
        for one in events { tally.apply(one) }
        func count(_ kind: CrewTrace.Kind) -> Int { events.filter { CrewTrace.Kind(event: $0) == kind }.count }
        XCTAssertEqual(tally.edits, count(.edit))
        XCTAssertEqual(tally.tests, count(.test))
        XCTAssertEqual(tally.blocked, count(.blocked))
        // A huddle counts once, at its start. Its round adds a mark and no count.
        XCTAssertEqual(tally.huddles, 1)
        XCTAssertEqual(count(.huddle), 2)
    }

    // MARK: Reset and the last event

    func testRunStartBeginsANewTrace() {
        var made = trace([event("tool.start", 1, kind: "edit"), event("guard.deny", 2)])
        XCTAssertEqual(made.marks.count, 2)
        XCTAssertNil(made.start)
        made.apply(event("run.start", 10))
        XCTAssertEqual(made.start, at(10))
        XCTAssertTrue(made.marks.isEmpty)
        XCTAssertEqual(made.lastAt, at(10))
        XCTAssertFalse(made.dropped)
    }

    func testAnyEventMovesTheLastEventAndAddsNoMark() {
        let made = trace([
            event("run.start", 0), event("tool.start", 5, kind: "git"), event("tool.end", 20, kind: "test"),
            event("tool.fail", 30, kind: "test"), event("prompt", 40), event("turn.end", 90),
        ])
        XCTAssertEqual(made.lastAt, at(90))
        XCTAssertTrue(made.marks.isEmpty)
    }

    // MARK: Merge

    func testAnEditWithinTwoSecondsMergesAndKeepsItsFirstTime() {
        let made = trace([
            event("tool.start", 0, kind: "edit"), event("tool.start", 2, kind: "edit"),
            event("tool.start", 4, kind: "edit"),
        ])
        XCTAssertEqual(made.marks, [CrewTrace.Mark(agent: "lead", kind: .edit, at: at(0), to: at(4))])
    }

    func testAnEditThreeSecondsLaterIsAnotherMark() {
        let made = trace([event("tool.start", 0, kind: "edit"), event("tool.start", 3, kind: "edit")])
        XCTAssertEqual(made.marks.count, 2)
        XCTAssertEqual(made.marks.map(\.at), [at(0), at(3)])
        XCTAssertEqual(made.marks.map(\.to), [at(0), at(3)])
    }

    func testAReadAndAHuddleMergeWithinTenSeconds() {
        let reads = trace([
            event("tool.start", 0, kind: "read"), event("tool.start", 10, kind: "search"),
            event("tool.start", 21, kind: "read"),
        ])
        XCTAssertEqual(reads.marks.count, 2, "10 s merges, 11 s does not")
        XCTAssertEqual(reads.marks[0].to, at(10))
        let huddle = trace([event("huddle.start", 0), event("huddle.round", 10), event("huddle.round", 25)])
        XCTAssertEqual(huddle.marks.count, 2)
        XCTAssertEqual(huddle.marks[0].to, at(10))
    }

    func testTwoAgentsOrTwoKindsNeverMerge() {
        let made = trace([
            event("tool.start", 0, "lead", kind: "edit"), event("tool.start", 1, "qa", kind: "edit"),
            event("tool.start", 1, "lead", kind: "test"),
        ])
        XCTAssertEqual(made.marks.count, 3)
    }

    /// A read and an edit that alternate each second still make one read and one edit, not twenty marks.
    func testAnInterleavedReadAndEditStreamStaysSpaced() {
        var events: [CrewEvent] = []
        for second in 0..<10 {
            events.append(event("tool.start", Double(second), kind: second.isMultiple(of: 2) ? "read" : "edit"))
        }
        let made = trace(events)
        XCTAssertEqual(made.marks.filter { $0.kind == .read }.count, 1)
        XCTAssertEqual(made.marks.filter { $0.kind == .edit }.count, 1)
        // Edits that are far apart stay apart, with reads between them.
        let apart = trace([
            event("tool.start", 0, kind: "edit"), event("tool.start", 1, kind: "read"),
            event("tool.start", 5, kind: "edit"), event("tool.start", 6, kind: "read"),
            event("tool.start", 10, kind: "edit"),
        ])
        XCTAssertEqual(apart.marks.filter { $0.kind == .edit }.count, 3)
        XCTAssertEqual(apart.marks.filter { $0.kind == .read }.count, 1)
    }

    // MARK: Caps

    func testTheCapOfEightyMarksForOneAgentDropsTheOldest() {
        let made = trace((0..<90).map { event("tool.start", Double($0) * 5, kind: "edit") })
        XCTAssertEqual(made.marks.count, CrewTrace.perAgentLimit)
        XCTAssertEqual(made.marks.first?.at, at(50), "the ten oldest went")
        XCTAssertEqual(made.marks.last?.at, at(89 * 5))
        XCTAssertTrue(made.dropped)
        XCTAssertTrue(made.isCut)
    }

    func testTheCapOfFourHundredMarksInAllDropsTheOldest() {
        var events: [CrewEvent] = []
        for round in 0..<70 {
            for agent in 0..<6 { events.append(event("tool.start", Double(round) * 5, "a\(agent)", kind: "edit")) }
        }
        let made = trace(events)
        XCTAssertEqual(made.marks.count, CrewTrace.totalLimit)
        XCTAssertTrue(made.dropped)
        XCTAssertEqual(made.marks.last?.at, at(69 * 5))
    }

    func testNothingIsDroppedBelowTheCaps() {
        let made = trace((0..<10).map { event("tool.start", Double($0) * 5, kind: "edit") })
        XCTAssertFalse(made.dropped)
        XCTAssertTrue(made.isCut, "no run.start was read, so older events are not shown")
        XCTAssertFalse(trace([event("run.start", 0), event("tool.start", 5, kind: "edit")]).isCut)
    }

    // MARK: Huddle and blocked

    func testAHuddleMarksEveryParticipantOnce() {
        let made = trace([event("huddle.start", 0, "lead", agents: ["pm", "qa", "lead", "pm"])])
        XCTAssertEqual(Set(made.marks.map(\.agent)), ["lead", "pm", "qa"])
        XCTAssertEqual(made.marks.count, 3)
        XCTAssertTrue(made.marks.allSatisfy { $0.kind == .huddle })
    }

    func testAGuardDenyMarksBlockedForItsAgent() {
        let made = trace([event("guard.deny", 4, "pm")])
        XCTAssertEqual(made.marks, [CrewTrace.Mark(agent: "pm", kind: .blocked, at: at(4), to: at(4))])
    }

    // MARK: Axis, lanes, and the run it belongs to

    func testTheAxisStartsAtRunStartAndIsAtLeastFiveMinutes() {
        let made = trace([event("run.start", 0), event("tool.start", 100, kind: "edit")])
        XCTAssertEqual(made.axis, CrewTrace.Axis(from: at(0), length: 300))
    }

    func testTheAxisReachesThirtySecondsPastTheLastMarkInWholeMinutes() {
        let made = trace([event("run.start", 0), event("tool.start", 400, kind: "edit")])
        // 400 + 30 = 430 s, rounded up to 480 s.
        XCTAssertEqual(made.axis?.length, 480)
        let exact = trace([event("run.start", 0), event("tool.start", 450, kind: "edit")])
        XCTAssertEqual(exact.axis?.length, 480, "480 s is a whole minute already")
    }

    func testANilStartUsesTheFirstMark() {
        let made = trace([event("tool.start", 100, kind: "read"), event("tool.start", 140, kind: "edit")])
        XCTAssertNil(made.start)
        XCTAssertEqual(made.axis?.from, at(100))
        XCTAssertNil(CrewTrace().axis)
        XCTAssertNil(trace([event("tool.end", 5)]).axis, "no start and no mark: nothing to draw")
    }

    func testLanesAreTheLeadThenByFirstMark() {
        let made = trace([
            event("tool.start", 1, "qa", kind: "edit"), event("tool.start", 2, "pm", kind: "read"),
            event("tool.start", 9, "qa", kind: "test"), event("tool.start", 12, "design", kind: "edit"),
        ])
        XCTAssertEqual(made.lanes(lead: "lead").agents, ["lead", "qa", "pm", "design"], "the lead has a lane with no mark")
        XCTAssertEqual(made.lanes(lead: nil).agents, ["qa", "pm", "design"])
        XCTAssertEqual(made.lanes(lead: "pm").agents, ["pm", "qa", "design"])
    }

    func testLanesStopAtSixAndCountTheRest() {
        let made = trace((0..<9).map { event("tool.start", Double($0), "a\($0)", kind: "edit") })
        let lanes = made.lanes(lead: "a0")
        XCTAssertEqual(lanes.agents, ["a0", "a1", "a2", "a3", "a4", "a5"])
        XCTAssertEqual(lanes.more, 3)
        XCTAssertEqual(made.lanes(lead: "a0", limit: 9).more, 0)
    }

    func testARunThatThisAppStartedShowsItsOwnTraceOnly() {
        let started = at(100)
        XCTAssertTrue(trace([event("run.start", 101)]).belongs(toRunStartedAt: started))
        XCTAssertTrue(trace([event("run.start", 98)]).belongs(toRunStartedAt: started), "2 s of slack")
        XCTAssertFalse(trace([event("run.start", 97)]).belongs(toRunStartedAt: started), "the last run's trace")
        XCTAssertFalse(trace([event("tool.start", 120, kind: "edit")]).belongs(toRunStartedAt: started), "no run.start yet")
        XCTAssertFalse(CrewTrace().belongs(toRunStartedAt: started))
    }

    /// A run of hours would draw hairlines 1 pt apart. The step grows so that at most 40 show.
    func testTheHairlinesStayUnderFortyForAnyRun() {
        XCTAssertEqual(CrewTraceStrip.hairlineStep(length: 300), 60, "5 minutes: one for each minute")
        XCTAssertEqual(CrewTraceStrip.hairlineStep(length: 40 * 60), 60, "40 minutes: still each minute")
        XCTAssertEqual(CrewTraceStrip.hairlineStep(length: 41 * 60), 120)
        XCTAssertEqual(CrewTraceStrip.hairlineStep(length: 4 * 3600), 360)
        for minutes in stride(from: 5.0, through: 24 * 60, by: 7) {
            let length = minutes * 60
            let step = CrewTraceStrip.hairlineStep(length: length)
            XCTAssertEqual(step.truncatingRemainder(dividingBy: 60), 0, "a whole minute, \(minutes)")
            XCTAssertLessThanOrEqual(length / step, 40, "\(minutes) minutes")
        }
    }

    // MARK: Words and what a mark holds

    func testTheSpokenLabelNamesWhoDidWhat() {
        let made = trace([
            event("run.start", 0), event("tool.start", 1, "lead", kind: "edit"), event("tool.start", 2, "lead", kind: "test"),
            event("guard.deny", 3, "qa"),
        ])
        let text = made.spoken(lead: "lead", names: ["lead": "Atlas", "qa": "Quinn"])
        XCTAssertEqual(text, "Activity in this run. Atlas: edits, tests. Quinn: blocked calls.")
        XCTAssertEqual(CrewTrace().spoken(lead: "lead", names: [:]), "No activity in this run yet.")
        let cut = trace([event("tool.start", 1, "pm", kind: "read")]).spoken(lead: nil, names: [:])
        XCTAssertEqual(cut, "Activity in this run. pm: reads. Older activity is not shown.")
    }

    func testAMarkHoldsNoPathNoTextAndNoNote() {
        let made = trace([event("tool.start", 1, kind: "edit", note: "Sources/Secret/Plan.swift")])
        let mark = try? XCTUnwrap(made.marks.first)
        let labels = mark.map { Mirror(reflecting: $0).children.compactMap(\.label) } ?? []
        XCTAssertEqual(labels, ["agent", "kind", "at", "to"])
        XCTAssertFalse(String(describing: made).contains("Secret"))
    }

    func testTheSourceImportsNoAppKitAndNoSwiftUI() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperMaster/Crew/CrewTrace.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("import AppKit"))
        XCTAssertFalse(text.contains("import SwiftUI"))
    }
}
