import Foundation

/// What the lab knows about a catalogue entry on *this* Mac.
struct LabInstallState: Sendable, Equatable {
    var isInstalled = false
    var directory: URL?
    var bytes: Int64 = 0
}

/// Which half of the page is showing.
enum LabTab: String, CaseIterable, Identifiable {
    /// Baseline against candidate, case by case. The page's reason to exist.
    case compare
    /// Every model in the run, ranked. Breadth, when the question is "which of
    /// these is worth a closer look".
    case leaderboard
    /// Head-to-head ratings with an interval, and blind votes on the cases the
    /// rules tie. Where the pick is made: "Use for cleanup" sits here.
    case arena

    var id: String { rawValue }
    var title: String {
        switch self {
        case .compare: return "Compare"
        case .leaderboard: return "Leaderboard"
        case .arena: return "Arena"
        }
    }
}

/// Which comparison rows to show. The default hides agreements: on a 92-case
/// suite, 80 rows of "both did the same thing" is where the 11 that matter hide.
enum LabRowFilter: String, CaseIterable, Identifiable {
    case disagreements
    case regressions
    case all

    var id: String { rawValue }
    var title: String {
        switch self {
        case .disagreements: return "Disagreements"
        case .regressions: return "Regressions"
        case .all: return "All cases"
        }
    }
}

/// Everything the Model Lab page reads and writes. Owned by `AppState`, dormant
/// until the page is opened — nothing here touches the disk or a model until
/// somebody asks for it, so `swift test` and the headless snapshot renderer build
/// an `AppState` without scanning for models. Same posture as
/// `UsageStore(load: false)` and `AgentSurfaceController`.
@MainActor
@Observable
final class LabController {
    // MARK: Selection

    var suite: LabSuite = .cleanup
    var tab: LabTab = .compare
    var filter: LabRowFilter = .disagreements
    /// Models ticked for the next run. Seeded with the shipped cleanup model so
    /// the first run has a baseline without anyone having to know that it needs one.
    var selectedModelIDs: Set<String> = [LabCatalog.shippedCleanup.id]
    var baselineID: String = LabCatalog.shippedCleanup.id
    var candidateID: String?
    /// Which stored run the page is showing. Nil means the newest.
    var selectedRunID: Int?
    /// Case row opened for its full text.
    var expandedCaseID: String?

    // MARK: State

    private(set) var installStates: [String: LabInstallState] = [:]
    private(set) var repoRoot: URL?
    private(set) var isActive = false
    /// Set by `seedForSnapshot`: votes are read and written in memory only, so a
    /// render can never touch a real vote file.
    private var isSnapshotSeed = false
    /// Models added on this Mac by Hugging Face id. Held here, read on
    /// `refresh()`, so the rail does not decode defaults on every render and the
    /// snapshot renderer never shows a real user's additions.
    private(set) var customModels: [LabCustomModel] = []

    // MARK: Adding a model

    /// What is typed in the rail's add field.
    var addInput = ""
    /// True while Hugging Face is being asked about `addInput`.
    private(set) var isCheckingModel = false
    /// Why the last add was refused, shown under the field until the next try.
    private(set) var addError: String?

    let runStore: LabRunStore
    let runner: LabBenchRunner

    // MARK: Arena

    /// The row picked in the Arena table, which "Use for" acts on.
    var arenaSelectedID: String?
    /// True while the blind vote sheet is open.
    var isVoting = false
    /// The vote just cast, so the sheet can name the two models after the fact.
    private(set) var lastVoteReveal: (vote: LabArenaVote, left: String, right: String)?
    /// Bumped by each vote, so the tab redraws. The caches below are written
    /// while a view reads `arenaBoard`, so they sit outside observation: a write
    /// to an observed property during a view update is a SwiftUI fault.
    private(set) var voteRevision = 0
    @ObservationIgnored private var votesByRun: [Int: [LabArenaVote]] = [:]
    @ObservationIgnored private var boardCache: (key: String, board: LabArenaBoard)?
    @ObservationIgnored private var referenceCache: (suite: LabSuite, references: [String: String], wordError: Set<String>)?
    @ObservationIgnored private let voteStore: LabArenaVoteStore

    private let defaults: UserDefaults

    init(load: Bool = false, defaults: UserDefaults = .standard,
         voteStore: LabArenaVoteStore = LabArenaVoteStore()) {
        self.defaults = defaults
        self.voteStore = voteStore
        let store = LabRunStore(load: load)
        runStore = store
        runner = LabBenchRunner(store: store)
        if load { activate() }
    }

    /// Read the disk once the page is actually on screen.
    func activate() {
        guard !isActive else { return }
        isActive = true
        refresh()
    }

    func refresh() {
        runStore.reload()
        repoRoot = LabPaths.resolvedRepoRoot(defaults: defaults)
        customModels = LabCustomModels.load(defaults: defaults)
        var states: [String: LabInstallState] = [:]
        for model in allModels {
            if let directory = LabPaths.installedDirectory(for: model) {
                states[model.id] = LabInstallState(
                    isInstalled: true, directory: directory,
                    bytes: LabPaths.directorySize(directory))
            } else {
                states[model.id] = LabInstallState()
            }
        }
        installStates = states
    }

    #if DEBUG
    /// Fill the page for the headless snapshot pass. Marks the controller active
    /// so the view's `activate()` does not immediately re-read the real disk over
    /// the seed.
    func seedForSnapshot(runs: [LabRun], installedIDs: Set<String>) {
        isActive = true
        isSnapshotSeed = true
        runStore.seedForSnapshot(runs)
        installStates = Dictionary(uniqueKeysWithValues: LabCatalog.builtIn.map { model in
            (model.id, LabInstallState(
                isInstalled: installedIDs.contains(model.id),
                // A path that cannot exist: the seeded state feeds a Delete
                // button, and a real directory here would make the snapshot pass
                // one stray click away from deleting something.
                directory: installedIDs.contains(model.id)
                    ? URL(fileURLWithPath: "/dev/null/model-lab-snapshot") : nil,
                bytes: installedIDs.contains(model.id) ? model.approximateDownloadBytes : 0))
        })
        repoRoot = URL(fileURLWithPath: "/repo")
        selectedRunID = runs.first?.id
        selectedModelIDs = Set(runs.first?.models.map(\.modelID) ?? [])
        reconcileSelection()
    }
    #endif

    func state(for model: LabModel) -> LabInstallState {
        installStates[model.id] ?? LabInstallState()
    }

    // MARK: Repo

    var repoPath: String { repoRoot?.path ?? "" }

    /// Point the lab at a checkout. Only accepted when the cases file is really
    /// there, so a wrong folder says so at the moment of choosing rather than at
    /// the start of a 15 minute run.
    @discardableResult
    func setRepoRoot(_ url: URL) -> Bool {
        guard LabPaths.isUsableRepoRoot(url) else { return false }
        defaults.set(url.path, forKey: LabPaths.repoOverrideKey)
        repoRoot = url
        return true
    }

    // MARK: Models

    /// The built-in catalogue, then the models added on this Mac.
    var allModels: [LabModel] { LabCatalog.builtIn + customModels.flatMap(\.models) }

    /// Models that can run the chosen suite. A normalizer offered for the
    /// tool-calling suite would score zero for a reason that has nothing to do
    /// with its quality, so it is not offered.
    var eligibleModels: [LabModel] {
        allModels.filter { $0.supports(suite.requiredRole) }
    }

    var selectedModels: [LabModel] {
        eligibleModels.filter { selectedModelIDs.contains($0.id) }
    }

    func toggle(_ model: LabModel) {
        if selectedModelIDs.contains(model.id) {
            selectedModelIDs.remove(model.id)
        } else {
            selectedModelIDs.insert(model.id)
        }
    }

    /// Total bytes a run would have to fetch first, so the page can say so before
    /// anything starts downloading.
    var pendingDownloadBytes: Int64 {
        selectedModels.filter { !state(for: $0).isInstalled }
            .reduce(0) { $0 + $1.approximateDownloadBytes }
    }

    /// Delete a model's files. Never offered for a model this build ships with:
    /// deleting the cleanup model from a page about benchmarks would break
    /// dictation, and the lab is not where that decision belongs.
    func canDelete(_ model: LabModel) -> Bool {
        guard state(for: model).isInstalled else { return false }
        return model.provenance == .candidate || model.provenance == .retired
            || model.provenance == .custom
    }

    func delete(_ model: LabModel) {
        guard canDelete(model), let directory = state(for: model).directory else { return }
        try? FileManager.default.removeItem(at: directory)
        releaseOverrides(of: model)
        refresh()
    }

    /// Look the typed id up on Hugging Face and, when the lab can run it, add it
    /// to the list and tick it for the next run.
    func addModel() async {
        guard !isCheckingModel else { return }
        isCheckingModel = true
        addError = nil
        let existing = Set(allModels.map { $0.huggingFaceId.lowercased() })
        let result = await LabHuggingFace.check(addInput, existingIDs: existing)
        isCheckingModel = false
        switch result {
        case .success(let added):
            LabCustomModels.save(LabCustomModels.load(defaults: defaults) + [added], defaults: defaults)
            addInput = ""
            refresh()
            if let first = added.models.first(where: { $0.supports(suite.requiredRole) }) {
                selectedModelIDs.insert(first.id)
            }
        case .failure(let rejection):
            addError = rejection.localizedDescription
        }
    }

    /// Take an added model off the list, and its files off the disk with it:
    /// a download nobody can reach from the page is a gigabyte nobody will find.
    /// Its reasoning row goes too, since it is the same files. Saved runs keep
    /// their results under the model's name.
    func remove(_ model: LabModel) {
        guard model.provenance == .custom else { return }
        if let directory = state(for: model).directory {
            try? FileManager.default.removeItem(at: directory)
        }
        let repo = model.huggingFaceId.lowercased()
        let gone = allModels.filter { $0.huggingFaceId.lowercased() == repo }
        LabCustomModels.save(
            LabCustomModels.load(defaults: defaults).filter { $0.huggingFaceId.lowercased() != repo },
            defaults: defaults)
        for row in gone {
            releaseOverrides(of: row)
            selectedModelIDs.remove(row.id)
        }
        refresh()
    }

    private func releaseOverrides(of model: LabModel) {
        for role in LabRole.allCases where LabModelOverride.modelID(for: role, defaults: defaults) == model.id {
            LabModelOverride.set(nil, for: role, defaults: defaults)
        }
    }

    // MARK: Overrides

    func overrideModel(for role: LabRole) -> LabModel? {
        LabModelOverride.model(for: role, defaults: defaults)
    }

    /// Point a shipped slot at a model, or hand it back with nil. Only takes
    /// effect on the next load of that model, which the copy beside the button
    /// says: the running app has the old one resident. (For the assistant that is
    /// the next chord: `MlxCleanupService.prepareAssistant` reloads when the
    /// resolved directory changes.)
    func use(_ model: LabModel?, for role: LabRole) {
        LabModelOverride.set(model?.id, for: role, defaults: defaults)
    }

    /// Never for a reasoning row: an overridden slot runs without reasoning
    /// (`LabModelOverride.directory` says why), so it would run something other
    /// than what the lab measured, and a model that always reasons would time out
    /// on every turn.
    func canUse(_ model: LabModel, for role: LabRole) -> Bool {
        LabModelOverride.isPermitted && !model.thinks && model.supports(role)
            && state(for: model).isInstalled
    }

    // MARK: Runs

    /// The run being shown: the one in flight, else the one picked from history,
    /// else the newest saved.
    var activeRun: LabRun? {
        if let live = runner.run, runner.isRunning { return live }
        if let id = selectedRunID, let stored = runStore.run(id: id) { return stored }
        return runner.run ?? runStore.runs.first
    }

    var baselineResult: LabModelResult? { activeRun?.result(modelID: baselineID) }

    var candidateResult: LabModelResult? {
        guard let candidateID else { return nil }
        return activeRun?.result(modelID: candidateID)
    }

    var comparisonRows: [LabComparisonRow] {
        let rows = LabComparison.rows(baseline: baselineResult, candidate: candidateResult)
        switch filter {
        case .all: return rows
        case .disagreements: return rows.filter { !$0.isAgreement }
        case .regressions: return rows.filter { $0.verdict == .regression }
        }
    }

    var comparisonSummary: LabComparison.Summary {
        LabComparison.summary(baseline: baselineResult, candidate: candidateResult)
    }

    /// Keep the two compared slots pointing at models the shown run actually has,
    /// so opening an old run does not leave the page comparing nothing.
    func reconcileSelection() {
        guard let run = activeRun, !run.models.isEmpty else { return }
        let ids = run.models.map(\.modelID)
        if !ids.contains(baselineID) { baselineID = ids[0] }
        if candidateID == nil || !ids.contains(candidateID!) {
            candidateID = ids.first { $0 != baselineID }
        }
    }

    func start() {
        guard !runner.isRunning else { return }
        runner.start(suite: suite, models: selectedModels, repoRoot: repoRoot)
        selectedRunID = runner.run?.id
        reconcileSelection()
    }

    func stop() { runner.stop() }

    // MARK: Arena

    /// The Arena tab for the shown run, or nil when fewer than two models ran.
    /// Cached on the run, its model count and its votes: the interval refits the
    /// ratings 200 times, which is too much for every frame. A run in flight is
    /// not ranked; its table would move under the hand.
    var arenaBoard: LabArenaBoard? {
        guard let run = activeRun, !(runner.isRunning && runner.run?.id == run.id),
              run.models.filter({ $0.failure == nil }).count > 1 else { return nil }
        _ = voteRevision
        let votes = votes(for: run.id)
        let key = "\(run.id)|\(run.models.count)|\(votes.count)"
        if let cached = boardCache, cached.key == key { return cached.board }
        let (references, wordError) = suiteReferences(run.suite)
        let board = LabArenaBoard.make(run: run, references: references,
                                       wordErrorVerdicts: wordError, votes: votes)
        boardCache = (key, board)
        return board
    }

    func votes(for runID: Int) -> [LabArenaVote] {
        if let cached = votesByRun[runID] { return cached }
        let loaded = isActive && !isSnapshotSeed ? voteStore.load(runID: runID) : []
        votesByRun[runID] = loaded
        return loaded
    }

    /// Record a vote on the duel the sheet is showing. `pick` is in screen terms
    /// (left, right); it is stored in arena terms, so shuffled sides cannot flip it.
    func vote(_ duel: LabArenaBoard.Duel, pick: LabArenaPick) {
        guard let run = activeRun else { return }
        let first = min(duel.left.modelID, duel.right.modelID)
        let leftIsFirst = duel.left.modelID == first
        let choice: LabArenaVote.Choice
        switch pick {
        case .left: choice = leftIsFirst ? .first : .second
        case .right: choice = leftIsFirst ? .second : .first
        case .tie: choice = .tie
        case .bothWrong: choice = .bothWrong
        }
        let vote = LabArenaVote(
            caseID: duel.caseID, first: first,
            second: leftIsFirst ? duel.right.modelID : duel.left.modelID,
            choice: choice, at: AppClock.now)
        var votes = votes(for: run.id)
        votes.append(vote)
        votesByRun[run.id] = votes
        if !isSnapshotSeed { voteStore.save(votes, runID: run.id) }
        lastVoteReveal = (vote, duel.left.modelName, duel.right.modelName)
        voteRevision += 1
    }

    /// The suite's references and which cases pass on word error, read once per
    /// suite. Without a checkout there are none, and ties stay ties.
    private func suiteReferences(_ suite: LabSuite) -> ([String: String], Set<String>) {
        if let cached = referenceCache, cached.suite == suite { return (cached.references, cached.wordError) }
        let sources = (try? LabSuiteLoader.load(suite, repoRoot: repoRoot))?.sources ?? [:]
        let references = sources.compactMapValues(\.reference)
        let wordError = Set(sources.filter { $0.value.maxReferenceWER != nil }.keys)
        referenceCache = (suite, references, wordError)
        return (references, wordError)
    }

    /// Write the shown run out in the shape `eval-score` and the run-history
    /// dashboard already read, and return where it went.
    @discardableResult
    func export() -> URL? {
        guard let run = activeRun else { return nil }
        let directory = LabPaths.runsDirectory.appendingPathComponent("export", isDirectory: true)
        let written = LabRunExport.write(run: run, to: directory)
        return written.isEmpty ? nil : directory
    }
}

/// Which side of the vote sheet won, in screen terms.
enum LabArenaPick: Sendable { case left, right, tie, bothWrong }
