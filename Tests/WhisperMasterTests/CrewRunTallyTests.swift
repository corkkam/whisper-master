import XCTest

@testable import WhisperMaster

final class CrewRunTallyTests: XCTestCase {
    private func event(_ name: String, kind: String? = nil) -> CrewEvent {
        CrewEvent(ts: crewDate("2026-11-27T14:00:00.000Z"), event: name, agent: "lead", project: "/p", kind: kind)
    }

    func testCountsEachKind() {
        var tally = CrewRunTally()
        for e in [event("run.start"), event("tool.start", kind: "edit"), event("tool.start", kind: "edit"),
                  event("tool.start", kind: "test"), event("tool.start", kind: "build"),
                  event("huddle.start"), event("guard.deny")] {
            tally.apply(e)
        }
        XCTAssertEqual(tally, CrewRunTally(edits: 2, tests: 2, huddles: 1, blocked: 1))
    }

    func testOtherEventsAndKindsCountNothing() {
        var tally = CrewRunTally()
        for e in [event("tool.start", kind: "read"), event("tool.start"), event("tool.end", kind: "edit"),
                  event("huddle.round"), event("huddle.end"), event("prompt"), event("turn.end"),
                  event("tool.fail", kind: "test")] {
            tally.apply(e)
        }
        XCTAssertEqual(tally, CrewRunTally())
    }

    func testRunStartBeginsAgain() {
        var tally = CrewRunTally()
        tally.apply(event("tool.start", kind: "edit"))
        tally.apply(event("guard.deny"))
        XCTAssertEqual(tally.edits, 1)
        tally.apply(event("run.start"))
        XCTAssertEqual(tally, CrewRunTally())
        tally.apply(event("tool.start", kind: "test"))
        XCTAssertEqual(tally, CrewRunTally(edits: 0, tests: 1, huddles: 0, blocked: 0))
    }

    func testSourceImportsNoAppKit() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperMaster/Crew/CrewRunTally.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("import AppKit"))
        XCTAssertFalse(text.contains("import SwiftUI"))
    }
}
