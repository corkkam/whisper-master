import XCTest

@testable import WhisperMaster

/// The Arena tab's pure half: votes folded into the fit, the bootstrap interval,
/// the queue of tied cases, and the markup that flags added words.
final class LabArenaBoardTests: XCTestCase {
    // Two models tie on every case by the rules. A vote is the only thing that
    // can separate them, and it must move the rating the way it was cast.
    func testAVoteReplacesTheTieItDecides() {
        let run = run([
            model("a", [result("c1", "Ship it Monday.")]),
            model("b", [result("c1", "Ship it on Monday.")]),
        ])
        let before = LabArena.standings(run: run)
        XCTAssertEqual(before[0].rating, before[1].rating, accuracy: 0.001)

        let vote = LabArenaVote(caseID: "c1", first: "a", second: "b", choice: .second, at: Date())
        let after = LabArena.standings(run: run, votes: [vote])
        XCTAssertEqual(after.first?.modelID, "b")
        XCTAssertEqual(after.first?.wins, 1)
        XCTAssertEqual(after.first?.ties, 0, "the vote replaced the tie rather than adding to it")
        XCTAssertEqual(after.first?.votes, 1)
    }

    // A vote stored as (b, a) must mean the same as (a, b) with the pick flipped,
    // so a run whose models were listed in another order cannot reverse it.
    func testAVoteReadsTheSameWhicheverWayRoundItWasStored() {
        let run = run([
            model("a", [result("c1", "x one")]),
            model("b", [result("c1", "x two")]),
        ])
        let stored = LabArenaVote(caseID: "c1", first: "b", second: "a", choice: .first, at: Date())
        XCTAssertEqual(LabArena.standings(run: run, votes: [stored]).first?.modelID, "b")
    }

    func testBothWrongDecidesNothing() {
        let run = run([
            model("a", [result("c1", "x one")]),
            model("b", [result("c1", "x two")]),
        ])
        let vote = LabArenaVote(caseID: "c1", first: "a", second: "b", choice: .bothWrong, at: Date())
        let standings = LabArena.standings(run: run, votes: [vote])
        XCTAssertEqual(standings[0].rating, standings[1].rating, accuracy: 0.001)
        XCTAssertEqual(standings[0].ties, 1)
    }

    // Only a tie whose words differ is worth a person's time, and a pair already
    // voted on a case never comes back.
    func testTheQueueHoldsTiesWithDifferentWordsAndNotYetVoted() {
        let run = run([
            model("a", [result("same", "Hello there."), result("diff", "Ship it Monday."),
                        result("decided", "x", passed: true)]),
            model("b", [result("same", "Hello  there."), result("diff", "Ship it on Monday."),
                        result("decided", "y", passed: false)]),
        ])
        let board = LabArenaBoard.make(run: run, references: [:], wordErrorVerdicts: [], votes: [])
        XCTAssertEqual(board.duels.map(\.caseID), ["diff"], "same words after whitespace, and a decided case, are left out")

        let vote = LabArenaVote(caseID: "diff", first: "a", second: "b", choice: .tie, at: Date())
        let afterVote = LabArenaBoard.make(run: run, references: [:], wordErrorVerdicts: [], votes: [vote])
        XCTAssertTrue(afterVote.duels.isEmpty)
        XCTAssertEqual(afterVote.voteCount, 1)
    }

    func testTheSidesAreShuffledStablyPerCase() {
        XCTAssertEqual(LabArena.Table.coin("dsp-002"), LabArena.Table.coin("dsp-002"))
        let coins = (0 ..< 40).map { LabArena.Table.coin("case-\($0)") }
        XCTAssertTrue(coins.contains(true) && coins.contains(false), "both sides get used")
    }

    // The interval holds the rating, is the same on every build of the board, and
    // is wide for a split field and narrow for a clear winner.
    func testTheIntervalHoldsTheRatingAndRepeats() {
        let cases = (0 ..< 30).map { "c\($0)" }
        let clear = run([
            model("strong", cases.map { result($0, "ok", passed: true) }),
            model("weak", cases.map { result($0, "no", passed: false) }),
        ])
        let board = LabArenaBoard.make(run: clear, references: [:], wordErrorVerdicts: [], votes: [])
        let again = LabArenaBoard.make(run: clear, references: [:], wordErrorVerdicts: [], votes: [])
        XCTAssertEqual(board, again)
        for row in board.rows {
            XCTAssertLessThanOrEqual(row.low, row.standing.rating + 0.001)
            XCTAssertGreaterThanOrEqual(row.high, row.standing.rating - 0.001)
        }
        XCTAssertGreaterThan(board.rows[0].low, board.rows[1].high, "a clean sweep does not overlap")

        let split = run([
            model("a", cases.enumerated().map { result($1, "ok", passed: $0 % 2 == 0) }),
            model("b", cases.enumerated().map { result($1, "ok", passed: $0 % 2 == 1) }),
        ])
        let even = LabArenaBoard.make(run: split, references: [:], wordErrorVerdicts: [], votes: [])
        XCTAssertLessThan(even.rows[0].low, even.rows[1].high, "an even split overlaps")
    }

    func testTheMarkupFlagsOnlyWordsTheInputNeverHad() {
        let input = "I don't want this to be a unilateral conversation."
        XCTAssertEqual(LabArenaMarkup.addedWords("I don't want this to become a one-sided conversation.", against: input),
                       [5, 7, 8])
        XCTAssertEqual(LabArenaMarkup.addedWords("i DON'T want this", against: input), [], "case is not a change")
        XCTAssertEqual(String(LabArenaMarkup.added("Ship it, now!", against: "ship").characters), "Ship it, now!",
                       "the text is rebuilt exactly")
    }

    func testVotesSurviveASaveAndLoad() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("arena-votes-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LabArenaVoteStore(directory: directory)
        XCTAssertEqual(store.load(runID: 3), [])
        let votes = [LabArenaVote(caseID: "c1", first: "a", second: "b", choice: .bothWrong,
                                  at: Date(timeIntervalSince1970: 1_800_000_000))]
        store.save(votes, runID: 3)
        XCTAssertEqual(store.load(runID: 3), votes)
        XCTAssertEqual(store.load(runID: 4), [], "a vote belongs to its own run")
    }

    // The controller turns a screen pick into an arena vote, whichever side the
    // shuffle put each model on, and never writes a file from a snapshot seed.
    @MainActor
    func testAPickOnTheLeftIsAVoteForTheModelShownThere() throws {
        let lab = LabController(load: false, voteStore: LabArenaVoteStore(
            directory: URL(fileURLWithPath: "/dev/null/arena-votes")))
        let run = run([
            model("a", [result("diff", "Ship it Monday.")]),
            model("b", [result("diff", "Ship it on Monday.")]),
        ])
        lab.seedForSnapshot(runs: [run], installedIDs: [])
        let duel = try XCTUnwrap(lab.arenaBoard?.duels.first)
        lab.vote(duel, pick: .left)
        XCTAssertEqual(lab.arenaBoard?.rows.first?.id, duel.left.modelID)
        XCTAssertEqual(lab.lastVoteReveal?.left, duel.left.modelName)
        XCTAssertTrue(lab.arenaBoard?.duels.isEmpty ?? false)
    }

    // MARK: - Helpers

    private func result(_ id: String, _ output: String, passed: Bool = true) -> LabCaseResult {
        LabCaseResult(
            id: id, category: "test", target: "light", inputKind: "text", prompt: id,
            deterministic: "input for \(id)", modelOutput: output, finalOutput: output,
            guardAccepted: true, passed: passed, latencyMs: 100)
    }

    private func model(_ id: String, _ cases: [LabCaseResult]) -> LabModelResult {
        var result = LabModelResult(modelID: id, modelName: id.uppercased())
        result.cases = cases
        return result
    }

    private func run(_ models: [LabModelResult]) -> LabRun {
        var run = LabRun(id: 1, suite: .cleanup, startedAt: Date(), appVersion: "1", machine: "test")
        run.models = models
        return run
    }
}
