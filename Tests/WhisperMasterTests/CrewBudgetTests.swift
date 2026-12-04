import XCTest

@testable import WhisperMaster

final class CrewBudgetTests: XCTestCase {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) -> T? {
        try? JSONDecoder().decode(type, from: Data(json.utf8))
    }

    /// The shape of `crew budget --json`, from a live run with a stale snapshot.
    private let stale = """
    {"account": "shob", "level": "L2", "configured_level": "L2",
     "stop": {"project": false, "global": false},
     "windows": {"five_hour": {"used_pct": 98.0, "limit_pct": 90.0, "resets_at": null, "unknown": true, "age_s": 512505},
                 "seven_day": {"used_pct": null, "limit_pct": 80.0, "resets_at": null, "unknown": true, "age_s": null}},
     "overage": false, "today": {"spent_usd": 1.24, "cap_usd": 25.0}}
    """

    func testBudgetDecodes() throws {
        let budget = try XCTUnwrap(decode(CrewBudget.self, stale))
        XCTAssertEqual(budget.account, "shob")
        XCTAssertEqual(budget.level, "L2")
        XCTAssertEqual(budget.configuredLevel, "L2")
        XCTAssertEqual(budget.stop, CrewBudget.Stop(project: false, global: false))
        XCTAssertEqual(budget.fiveHour?.limitPct, 90)
        XCTAssertEqual(budget.sevenDay?.limitPct, 80)
        XCTAssertEqual(budget.fiveHour?.ageSeconds, 512505)
        XCTAssertEqual(budget.today, CrewBudget.Today(spentUSD: 1.24, capUSD: 25))
        XCTAssertEqual(budget.overage, false)
    }

    func testAnUnknownReadingDrawsNoNumberEvenWhenOneIsThere() throws {
        let budget = try XCTUnwrap(decode(CrewBudget.self, stale))
        XCTAssertEqual(budget.fiveHour?.usedPct, 98)
        XCTAssertNil(budget.fiveHour?.reading)
        XCTAssertNil(budget.sevenDay?.reading)
    }

    func testAKnownReadingDrawsItsNumber() throws {
        let json = """
        {"windows": {"five_hour": {"used_pct": 38.0, "limit_pct": 90.0, "unknown": false, "age_s": 7200}}}
        """
        let budget = try XCTUnwrap(decode(CrewBudget.self, json))
        XCTAssertEqual(budget.fiveHour?.reading, 38)
        // A window with no `unknown` key is not trusted.
        let bare = try XCTUnwrap(decode(CrewBudget.self, "{\"windows\":{\"five_hour\":{\"used_pct\":5}}}"))
        XCTAssertNil(bare.fiveHour?.reading)
    }

    func testEveryFieldIsOptionalAndExtraKeysAreIgnored() throws {
        let empty = try XCTUnwrap(decode(CrewBudget.self, "{}"))
        XCTAssertEqual(empty, CrewBudget())
        let extra = try XCTUnwrap(decode(CrewBudget.self, """
        {"level": "L3", "runs": [{"run_id": "r-1"}], "task": {"spent_usd": 1}, "future": {"a": 1}}
        """))
        XCTAssertEqual(extra.level, "L3")
        XCTAssertNil(extra.windows)
        XCTAssertNil(extra.today)
    }

    func testConfigGet() throws {
        let config = try XCTUnwrap(decode(CrewBudget.Config.self, """
        {"v":1,"task_cap_usd":{"value":3.0,"min":1.05,"max":25.0},"in_flight":false}
        """))
        XCTAssertEqual(config.taskCap, CrewBudget.Cap(value: 3, min: 1.05, max: 25))
        XCTAssertEqual(config.inFlight, false)
        XCTAssertEqual(try XCTUnwrap(decode(CrewBudget.Config.self, "{}")), CrewBudget.Config())
    }

    func testSetResult() throws {
        let done = try XCTUnwrap(decode(CrewBudget.SetResult.self, """
        {"ok":true,"key":"task_cap_usd","old":3.0,"new":4.0}
        """))
        XCTAssertEqual(done.ok, true)
        XCTAssertEqual(done.old, 3)
        XCTAssertEqual(done.new, 4)
        let refused = try XCTUnwrap(decode(CrewBudget.SetResult.self, "{\"ok\":false,\"error\":\"out of range\"}"))
        XCTAssertEqual(refused.ok, false)
        XCTAssertEqual(refused.error, "out of range")
    }
}
