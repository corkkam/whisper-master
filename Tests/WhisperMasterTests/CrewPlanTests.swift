import XCTest

@testable import WhisperMaster

final class CrewPlanTests: XCTestCase {
    private let full = """
    # Plan: clearer hero first line for developers (t-20261127-2106-f851)

    ## Goal
    Replace the homepage hero headline so a developer sees who it is for.

    ## Route
    type copy, tag user-facing, assignee lead, huddle true.

    ## Files
    - `whisper-master-landing-page/components/plates/DictatedHeadline.tsx`: `SPOKEN` tokens and `FINAL`.
    - Read only: `components/sections/Hero.tsx` (sub line).

    ## Interface touched
    None. Copy only.

    ## Open question
    Which first line tells a developer that this product is for them?

    ## Steps (after approval)
    1. Worktree off `main`.
    2. Edit `SPOKEN` and `FINAL` only.
    3. `pnpm build`.

    ## Tests
    - `pnpm build` passes.
    - Manual: the settled headline equals `FINAL`.
    """

    private let fast = """
    ## Goal
    Append one line to `.crew/BACKLOG.md`. Change nothing else.

    ## Route
    type docs, fast path.

    ## Steps
    1. After approval: append the line.
    2. Confirm with `git diff`.
    """

    private let route = Data("""
    {"task_id":"t-1","gate_tags":["user-facing","privacy"],"owner_gate":false,
     "parts":{"2":{"advisers":["design","pm"],"gate_tags":["privacy"]},
              "10":{"advisers":["qa"],"gate_tags":[]},
              "1":{"advisers":["pm","user"],"gate_tags":["user-facing"]}}}
    """.utf8)

    func testFullPlan() throws {
        let plan = try XCTUnwrap(CrewPlan.parse(plan: full, route: nil))
        XCTAssertEqual(plan.title, "clearer hero first line for developers")
        XCTAssertEqual(plan.goal, "Replace the homepage hero headline so a developer sees who it is for.")
        XCTAssertEqual(plan.files, ["whisper-master-landing-page/components/plates/DictatedHeadline.tsx",
                                    "components/sections/Hero.tsx"])
        XCTAssertEqual(plan.steps.count, 3)
        XCTAssertEqual(plan.steps.first, "Worktree off `main`.")
        XCTAssertEqual(plan.tests, ["`pnpm build` passes.", "Manual: the settled headline equals `FINAL`."])
        XCTAssertEqual(plan.question, "Which first line tells a developer that this product is for them?")
    }

    func testFastPathPlanHasOnlyGoalRouteAndSteps() throws {
        let plan = try XCTUnwrap(CrewPlan.parse(plan: fast, route: nil))
        XCTAssertNil(plan.title)
        XCTAssertEqual(plan.goal, "Append one line to `.crew/BACKLOG.md`. Change nothing else.")
        XCTAssertTrue(plan.files.isEmpty)
        XCTAssertTrue(plan.tests.isEmpty)
        XCTAssertEqual(plan.steps.count, 2)
        // No open question: the Goal is what the owner approves.
        XCTAssertEqual(plan.question, "Approve this plan?\nAppend one line to `.crew/BACKLOG.md`. Change nothing else.")
    }

    func testOpenQuestionWinsOverGoal() throws {
        let plan = try XCTUnwrap(CrewPlan.parse(plan: full, route: nil))
        XCTAssertFalse(plan.question?.hasPrefix("Approve this plan?") ?? true)
        // A section that says none does not count as a question.
        let none = "## Goal\nDo it.\n\n## Open question\nNone.\n"
        XCTAssertEqual(CrewPlan.parse(plan: none, route: nil)?.question, "Approve this plan?\nDo it.")
    }

    func testQuestionRuleMatchesCrewRuns() throws {
        for text in [full, fast, "## Goal\nOnly a goal.\n", "## Open question\nAsk?\n"] {
            let expected = CrewRuns.section("Open question", inPlan: text)
                ?? CrewRuns.section("Goal", inPlan: text).map { "Approve this plan?\n" + $0 }
            XCTAssertEqual(CrewPlan.parse(plan: text, route: nil)?.question, expected)
        }
    }

    func testTitleForms() {
        XCTAssertEqual(CrewPlan.parse(plan: "# Plan — a dash title\n\n## Goal\nx\n", route: nil)?.title, "a dash title")
        XCTAssertEqual(CrewPlan.parse(plan: "# Plan: with (parens) inside (t-1-2)\n", route: nil)?.title, "with (parens) inside")
        XCTAssertNil(CrewPlan.parse(plan: "# Plan:\n## Goal\nx\n", route: nil)?.title)
        XCTAssertNil(CrewPlan.parse(plan: "# Something else\n## Goal\nx\n", route: nil)?.title)
    }

    func testFirstSectionOfANameWins() throws {
        let plan = try XCTUnwrap(CrewPlan.parse(plan: "## Goal\nfirst\n\n## Goal\nsecond\n", route: nil))
        XCTAssertEqual(plan.goal, "first")
    }

    func testRouteGivesGatesAndAdvisersInPartOrder() throws {
        let plan = try XCTUnwrap(CrewPlan.parse(plan: nil, route: route))
        XCTAssertEqual(plan.gates, ["user-facing", "privacy"])
        // Part 1, then 2, then 10 (a numeric order), each adviser once.
        XCTAssertEqual(plan.advisers, ["pm", "user", "design", "qa"])
        XCTAssertNil(plan.goal)
    }

    func testPlanAndRouteTogether() throws {
        let plan = try XCTUnwrap(CrewPlan.parse(plan: fast, route: route))
        XCTAssertEqual(plan.advisers.count, 4)
        XCTAssertEqual(plan.steps.count, 2)
    }

    func testNothingGivesNil() {
        XCTAssertNil(CrewPlan.parse(plan: nil, route: nil))
        XCTAssertNil(CrewPlan.parse(plan: "", route: Data("not json".utf8)))
        XCTAssertNil(CrewPlan.parse(plan: nil, route: Data("[1,2]".utf8)))
    }
}
