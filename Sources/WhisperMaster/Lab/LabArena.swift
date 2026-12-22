import Foundation

#if SWIFT_PACKAGE
import EvalScoreKit
#endif

/// An arena ranking over one run: every pair of models meets on every case, and
/// the head-to-head results become one rating per model, on the Elo scale an LLM
/// arena prints.
///
/// **Why a rating when the run already has a pass rate.** A pass rate says how
/// often each model cleared the bar; it cannot say which of two models that both
/// cleared it did better, and with four or more models the table ties a lot. The
/// arena breaks those ties case by case — on reference word error where the case
/// has a reference — and folds the result into a Bradley-Terry fit, so a model
/// that wins narrowly and often ranks above one that wins rarely and big.
///
/// How one case is decided between two models:
/// 1. A pass beats a fail.
/// 2. Both passed or both failed, and the case has a `reference`: the lower word
///    error against it wins, if the gap is at least one word in twenty.
/// 3. Otherwise a tie, which counts as half a win each.
///
/// **A case whose verdict *is* a word-error limit skips step 1**
/// (`max_reference_wer`, the public disfluency suite). There the pass is the same
/// measurement with a line drawn through it, so ruling on it first made a
/// 0.2-point difference across the line a full win while a 4-point difference on
/// one side of it was a tie. Those cases are decided on word error and the margin
/// alone.
///
/// The ratings are a fit, not a running Elo, so the order the cases ran in does
/// not move them. Every pair also gets one virtual tie, so a model that won
/// every meeting has a finite rating instead of an infinite one.
enum LabArena {
    struct Standing: Equatable, Sendable {
        let modelID: String
        let modelName: String
        /// 1000 is the field's average. 400 points is 10:1 odds per case.
        let rating: Double
        let wins: Int
        let losses: Int
        let ties: Int
        /// Blind votes this model took part in. Each one replaced a mechanical tie.
        var votes: Int = 0
    }

    enum Outcome: Equatable { case first, second, tie }

    /// The word error gap below which two outputs count as equally close.
    static let referenceMargin = 0.05

    static func decide(
        _ a: LabCaseResult, _ b: LabCaseResult, reference: String?, verdictIsWordError: Bool = false
    ) -> Outcome {
        let hasReference = !(reference ?? "").isEmpty
        if a.passed != b.passed, !(verdictIsWordError && hasReference) { return a.passed ? .first : .second }
        guard let reference, hasReference else { return .tie }
        let werA = WER.score(reference: reference, hypothesis: a.finalOutput)
        let werB = WER.score(reference: reference, hypothesis: b.finalOutput)
        if abs(werA - werB) < referenceMargin { return .tie }
        return werA < werB ? .first : .second
    }

    /// Ranked best first. Models that failed to run sit out; a case missing from
    /// either side of a pair is skipped for that pair rather than scored.
    /// `wordErrorVerdicts` names the cases whose pass rule is a word-error limit.
    /// A vote replaces the mechanical tie on its case and pair. One table
    /// (`LabArena.Table`) decides every case for this, the Arena tab and its
    /// interval, so the bench's printout and the page cannot rank differently.
    static func standings(
        run: LabRun, references: [String: String] = [:], wordErrorVerdicts: Set<String> = [],
        votes: [LabArenaVote] = []
    ) -> [Standing] {
        Table(run: run, references: references, wordErrorVerdicts: wordErrorVerdicts, votes: votes)
            .standings()
    }

    /// Hunter's MM iteration for Bradley-Terry strengths. `points[i][j]` is what i
    /// scored against j. Converges in a few dozen rounds for a handful of models.
    static func bradleyTerry(_ points: [[Double]], rounds: Int = 500) -> [Double] {
        let n = points.count
        var p = Array(repeating: 1.0, count: n)
        for _ in 0 ..< rounds {
            var next = p
            for i in 0 ..< n {
                let won = points[i].reduce(0, +)
                var denominator = 0.0
                for j in 0 ..< n where j != i {
                    let meetings = points[i][j] + points[j][i]
                    if meetings > 0 { denominator += meetings / (p[i] + p[j]) }
                }
                next[i] = denominator > 0 ? won / denominator : p[i]
            }
            let scale = next.reduce(0, +) / Double(n)
            p = next.map { $0 / scale }
        }
        return p
    }
}
