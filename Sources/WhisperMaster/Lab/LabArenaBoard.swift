import Foundation

/// One blind A/B vote on a case the mechanical rules tied.
///
/// `first` and `second` are the pair in the order the arena compares them, not
/// the order they were shown: the sheet shuffles the sides so a model cannot be
/// recognised by its position.
struct LabArenaVote: Codable, Equatable, Sendable {
    enum Choice: String, Codable, Sendable {
        case first, second, tie
        /// Neither output is acceptable. It decides nothing between the two, so
        /// it scores as a tie, but it is kept apart because "both wrong" is the
        /// case worth adding to a suite.
        case bothWrong
    }

    let caseID: String
    let first: String
    let second: String
    let choice: Choice
    let at: Date

    var outcome: LabArena.Outcome {
        switch choice {
        case .first: return .first
        case .second: return .second
        case .tie, .bothWrong: return .tie
        }
    }
}

/// Votes for one run, one file each: `ModelLab/votes/run-<id>.json`.
///
/// Beside the runs folder, not in it, because `LabRunStore.reload` decodes every
/// `.json` there as a run. A vote names model ids that only mean something inside
/// its run, so a vote file is never shared across runs.
struct LabArenaVoteStore {
    let directory: URL

    init(directory: URL = LabPaths.runsDirectory.deletingLastPathComponent()
            .appendingPathComponent("votes", isDirectory: true)) {
        self.directory = directory
    }

    func load(runID: Int) -> [LabArenaVote] {
        guard let data = try? Data(contentsOf: url(runID)) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([LabArenaVote].self, from: data)) ?? []
    }

    func save(_ votes: [LabArenaVote], runID: Int) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(votes) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url(runID), options: .atomic)
    }

    private func url(_ runID: Int) -> URL {
        directory.appendingPathComponent("run-\(runID).json")
    }
}

/// What the Arena tab shows for one run: ratings with an interval, the records,
/// and the tied cases still waiting for a vote. Built once per run and vote
/// count by `LabController`, never per frame: the interval refits the ratings
/// `resamples` times.
struct LabArenaBoard: Equatable {
    struct Row: Equatable, Identifiable {
        let standing: LabArena.Standing
        /// 95% of resampled ratings fall between these.
        let low: Double
        let high: Double
        var id: String { standing.modelID }
    }

    /// One tied case, put to a person with the sides shuffled.
    struct Duel: Equatable, Identifiable {
        let caseID: String
        /// What the models were handed: the text after the deterministic passes.
        let input: String
        let left: Side
        let right: Side
        var id: String { "\(caseID)|\(left.modelID)|\(right.modelID)" }

        struct Side: Equatable {
            let modelID: String
            let modelName: String
            let output: String
        }
    }

    let rows: [Row]
    let duels: [Duel]
    let voteCount: Int

    static let resamples = 200

    static func make(
        run: LabRun, references: [String: String], wordErrorVerdicts: Set<String>,
        votes: [LabArenaVote]
    ) -> LabArenaBoard {
        let table = LabArena.Table(run: run, references: references,
                                   wordErrorVerdicts: wordErrorVerdicts, votes: votes)
        let standings = table.standings()
        let intervals = table.intervals(resamples: resamples)
        let rows = standings.map { standing in
            let band = intervals[standing.modelID] ?? (standing.rating, standing.rating)
            return Row(standing: standing, low: band.low, high: band.high)
        }
        return LabArenaBoard(
            rows: rows,
            duels: table.duels(order: standings.map(\.modelID)),
            voteCount: votes.count)
    }
}

extension LabArena {
    /// Every pair's outcome on every case, decided once. Standings, intervals and
    /// the vote queue all read it, so they can never disagree about a case.
    struct Table {
        let models: [LabModelResult]
        let caseIDs: [String]
        /// `pairs[k]` is a pair of model indices; `outcomes[k][c]` is how case `c`
        /// went between them, nil when one side has no result for it.
        let pairs: [(Int, Int)]
        let outcomes: [[Outcome?]]
        /// Pairs and cases a person decided, which the table already counts.
        let voted: Set<String>
        let votesPerModel: [Int]
        private let byID: [[String: LabCaseResult]]

        init(run: LabRun, references: [String: String], wordErrorVerdicts: Set<String>,
             votes: [LabArenaVote] = []) {
            let models = run.models.filter { $0.failure == nil && !$0.cases.isEmpty }
            self.models = models
            let byID = models.map {
                Dictionary($0.cases.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
            self.byID = byID
            caseIDs = models.first?.cases.map(\.id) ?? []

            var votesByKey: [String: LabArenaVote] = [:]
            for vote in votes { votesByKey[Self.key(vote.caseID, vote.first, vote.second)] = vote }

            var pairs: [(Int, Int)] = []
            var outcomes: [[Outcome?]] = []
            var voted: Set<String> = []
            var perModel = Array(repeating: 0, count: models.count)
            for i in models.indices {
                for j in models.indices where j > i {
                    pairs.append((i, j))
                    outcomes.append(caseIDs.map { caseID in
                        guard let a = byID[i][caseID], let b = byID[j][caseID] else { return nil }
                        let idA = models[i].modelID, idB = models[j].modelID
                        if let vote = votesByKey[Self.key(caseID, idA, idB)] {
                            voted.insert(Self.key(caseID, idA, idB))
                            perModel[i] += 1; perModel[j] += 1
                            // A vote is stored in arena order, but read it either way
                            // round, so reordered models cannot flip its meaning.
                            return vote.first == idA ? vote.outcome : vote.outcome.flipped
                        }
                        return LabArena.decide(a, b, reference: references[caseID],
                                               verdictIsWordError: wordErrorVerdicts.contains(caseID))
                    })
                }
            }
            self.pairs = pairs
            self.outcomes = outcomes
            self.voted = voted
            votesPerModel = perModel
        }

        /// A key for a case and an unordered pair.
        static func key(_ caseID: String, _ a: String, _ b: String) -> String {
            a < b ? "\(caseID)|\(a)|\(b)" : "\(caseID)|\(b)|\(a)"
        }

        /// Points each model took from each other over `cases` (indices into
        /// `caseIDs`, repeats allowed), ties as half, plus one virtual tie a pair.
        func points(over cases: [Int]) -> [[Double]] {
            var points = Array(repeating: Array(repeating: 0.0, count: models.count), count: models.count)
            for (k, (i, j)) in pairs.enumerated() {
                for c in cases {
                    switch outcomes[k][c] {
                    case .first?: points[i][j] += 1
                    case .second?: points[j][i] += 1
                    case .tie?: points[i][j] += 0.5; points[j][i] += 0.5
                    case nil: break
                    }
                }
                points[i][j] += 0.5; points[j][i] += 0.5
            }
            return points
        }

        func ratings(_ points: [[Double]]) -> [Double] {
            let logs = LabArena.bradleyTerry(points).map { log10($0) }
            let mean = logs.reduce(0, +) / Double(max(1, logs.count))
            return logs.map { 1000 + 400 * ($0 - mean) }
        }

        func standings() -> [Standing] {
            let rating = ratings(points(over: Array(caseIDs.indices)))
            var record = Array(repeating: (wins: 0, losses: 0, ties: 0), count: models.count)
            for (k, (i, j)) in pairs.enumerated() {
                for outcome in outcomes[k] {
                    switch outcome {
                    case .first?: record[i].wins += 1; record[j].losses += 1
                    case .second?: record[j].wins += 1; record[i].losses += 1
                    case .tie?: record[i].ties += 1; record[j].ties += 1
                    case nil: break
                    }
                }
            }
            return models.indices.map { i in
                Standing(modelID: models[i].modelID, modelName: models[i].modelName,
                         rating: rating[i], wins: record[i].wins, losses: record[i].losses,
                         ties: record[i].ties, votes: votesPerModel[i])
            }
            .enumerated()
            .sorted { $0.element.rating != $1.element.rating ? $0.element.rating > $1.element.rating : $0.offset < $1.offset }
            .map(\.element)
        }

        /// The 2.5th and 97.5th percentile rating of each model over `resamples`
        /// draws of the cases with replacement. Seeded, so the same run always
        /// shows the same interval.
        func intervals(resamples: Int, seed: UInt64 = 0x5EED_A2E4A) -> [String: (low: Double, high: Double)] {
            guard caseIDs.count > 1, models.count > 1, resamples > 0 else { return [:] }
            var rng = SplitMix64(seed: seed)
            var samples = Array(repeating: [Double](), count: models.count)
            for _ in 0 ..< resamples {
                let draw = (0 ..< caseIDs.count).map { _ in Int(rng.next() % UInt64(caseIDs.count)) }
                for (i, value) in ratings(points(over: draw)).enumerated() { samples[i].append(value) }
            }
            var out: [String: (Double, Double)] = [:]
            for (i, model) in models.enumerated() {
                let sorted = samples[i].sorted()
                let low = sorted[Int((Double(sorted.count - 1) * 0.025).rounded())]
                let high = sorted[Int((Double(sorted.count - 1) * 0.975).rounded())]
                out[model.modelID] = (low, high)
            }
            return out
        }

        /// Cases the rules tied for two models whose outputs differ, one pair per
        /// case and not yet voted on. The pair is the first tied one in `order`
        /// (best rated first), so votes go where they move the top of the table.
        /// Identical outputs are left out: there is nothing for a person to pick.
        func duels(order: [String]) -> [LabArenaBoard.Duel] {
            let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
            let ranked = pairs.enumerated().sorted { lhs, rhs in
                let l = (rank[models[lhs.element.0].modelID] ?? .max, rank[models[lhs.element.1].modelID] ?? .max)
                let r = (rank[models[rhs.element.0].modelID] ?? .max, rank[models[rhs.element.1].modelID] ?? .max)
                return min(l.0, l.1) != min(r.0, r.1) ? min(l.0, l.1) < min(r.0, r.1) : max(l.0, l.1) < max(r.0, r.1)
            }
            var out: [LabArenaBoard.Duel] = []
            for (c, caseID) in caseIDs.enumerated() {
                for (k, (i, j)) in ranked where outcomes[k][c] == .tie {
                    let idA = models[i].modelID, idB = models[j].modelID
                    guard !voted.contains(Self.key(caseID, idA, idB)),
                          let a = byID[i][caseID], let b = byID[j][caseID],
                          Self.normalized(a.finalOutput) != Self.normalized(b.finalOutput)
                    else { continue }
                    let sideA = LabArenaBoard.Duel.Side(modelID: idA, modelName: models[i].modelName, output: a.finalOutput)
                    let sideB = LabArenaBoard.Duel.Side(modelID: idB, modelName: models[j].modelName, output: b.finalOutput)
                    let swap = Self.coin(caseID)
                    out.append(LabArenaBoard.Duel(
                        caseID: caseID, input: a.deterministic,
                        left: swap ? sideB : sideA, right: swap ? sideA : sideB))
                    break
                }
            }
            return out
        }

        static func normalized(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        /// A stable coin per case. `hashValue` is seeded per process, so the
        /// sides would move between launches.
        static func coin(_ caseID: String) -> Bool {
            caseID.unicodeScalars.reduce(UInt32(2166136261)) { ($0 ^ $1.value) &* 16777619 } & 1 == 1
        }
    }
}

extension LabArena.Outcome {
    var flipped: LabArena.Outcome {
        switch self {
        case .first: return .second
        case .second: return .first
        case .tie: return .tie
        }
    }
}

/// A small seeded generator, so a bootstrap interval is the same on every render.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
