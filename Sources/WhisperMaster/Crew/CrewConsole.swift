import Foundation
import Observation

/// The autonomy levels a click may set. L4 and L5 reach further than a click should
/// (they unlock unattended runs), so they stay in the terminal and cannot be sent from here.
enum CrewAutonomy: String, CaseIterable, Sendable {
    case l1 = "L1", l2 = "L2", l3 = "L3"
}

/// One line of the setup checklist.
struct CrewSetupStep: Equatable, Sendable {
    enum Kind: String, Sendable { case claude, kit, project, handOff }

    var kind: Kind
    var done: Bool
    /// What was found: the kit's path, the project's name.
    var detail: String?
}

/// The one thing the Stage shows. Whether every Crew run is stopped is a separate flag
/// (`CrewConsole.isStopped`) that overlays each of these.
enum CrewStage: Equatable {
    case setup([CrewSetupStep])
    case idle
    /// This app started the run.
    case running
    /// A run that a terminal started works in the project.
    case external
    /// A plan waits for the person.
    case deciding(CrewTask)
    case finished(CrewTask)
}

/// The model of the Crew console, the page where a person gives the Crew a task, watches it,
/// decides, reviews and finds it again. Every start, stop and answer goes through `CrewRuns`,
/// `CrewAgents` and `CrewCLI`, the paths the chord and the rail use, so the page adds no second
/// way to run. It reads history from `CrewHistory` and the limits from `crew budget --json`.
///
/// Dormant until `start()`: tests and the snapshot renderer start no loop. While started it
/// polls every 2 s (file stats only; `CrewHistory` re-reads when a file changed), and every
/// file and process call runs off the main actor. Every assignment is change-guarded.
///
/// `crew autonomy` and `crew config set` refuse a caller with no terminal, so they run under a
/// pty (`CrewCLI`, `person: true`). Only a click may call `setAutonomy` and `setTaskCap`:
/// never voice, a tool or a model.
@MainActor
@Observable
final class CrewConsole {
    /// What the kit and Claude Code look like on this Mac.
    struct Probe: Equatable, Sendable {
        var claude: Bool
        /// The kit's shim, as a path to show, or nil when it is missing.
        var kit: String?
        /// The kit's version, from the shim. Nil when the shim names none. The default is a kit that
        /// is new enough, so a probe that does not say is not an old kit.
        var kitVersion: String? = CrewRuns.minKit
    }

    nonisolated static let noPlan = "No plan on disk"
    nonisolated static let chooseProject = "Choose a project first."
    /// What the task box says while every run is stopped. The app lifts only a STOP that it wrote, so a STOP
    /// from a terminal does not offer Resume.
    nonisolated static let appStopText = "Every Crew run is stopped. Resume first."
    nonisolated static let foreignStopText = "Every Crew run is stopped from a terminal. Resume it there."
    nonisolated static let unpinnedText = "This project does not choose a Claude login. Pin one first."
    /// How long the ledger may still show the run that this app just ended as open.
    nonisolated static let settleSeconds = 10.0
    nonisolated static let pollSeconds = 2.0

    // MARK: What the views read

    private(set) var tasks: [CrewTask] = []
    /// A reserve under 30 minutes old has no run row yet: a run works now.
    private(set) var inFlight = false
    private(set) var budget: CrewBudget?
    /// Nil until `config get` answers, and with a kit that has no `config`.
    private(set) var taskCap: CrewBudget.Cap?
    /// What the next task will run as, for example "Quick · Sonnet low · this run stops at $0.70". The
    /// kit's refusal when it refuses the task.
    private(set) var depthSummary: String?
    /// A call came back with "invalid choice" or "unrecognized arguments": the kit is older
    /// than this app. Depth falls back to Standard and the cap row has nothing to show.
    /// shortcut: only the preview and the Limits calls set it, so a Quick send inside the 300 ms
    /// before the preview answers reaches the kit, which rejects it in its own words; send after
    /// a wait if that ever shows.
    private(set) var kitOutdated = false
    /// Why the last action did nothing.
    private(set) var notice: String?
    /// Why the last write to Limits did not take.
    private(set) var limitsError: String?
    private(set) var prefs: CrewPrefs
    private(set) var probe: Probe
    var selectedTaskID: String?
    /// What the person typed and did not send. It is here and not in the view, so it outlives the page.
    let drafts = CrewDraft()
    /// `AppState.crewHandOffAllowed`, which the owner of both keeps in step.
    var handOffAllowed = false
    /// Tells the app when the page opens and closes (`AppState.crewConsoleOpen`), which keeps
    /// the Crew reader running while the faces are off.
    @ObservationIgnored var onOpen: ((Bool) -> Void)?
    /// The last action, so a test can wait for it.
    @ObservationIgnored private(set) var job: Task<Void, Never>?

    /// A run that a terminal started works in the project. Not the run that this app just ended: the
    /// kit closes its reserve a moment after the process ends, and a stop is slower still.
    var external: Bool { inFlight && !settling }

    var tally: CrewRunTally { agents.tally }
    var trace: CrewTrace { agents.trace }
    var isStopped: Bool { agents.stopped }
    /// What the STOP file says. Nil while nothing is stopped.
    var stopInfo: CrewStop? { agents.stopInfo }
    /// This app wrote the STOP, so this app may lift it. A STOP that has no reading counts as another's.
    var stoppedByApp: Bool { isStopped && agents.stopInfo?.byApp == true }
    /// The login the project's runs use, read from its `crew.json`. The chip, the composer and `CrewRuns` agree.
    var pin: CrewPin { agents.pin }
    /// What the task box says while every run is stopped.
    var stoppedText: String { stoppedByApp ? Self.appStopText : Self.foreignStopText }
    /// What a person pastes in Terminal to lift a STOP that the app did not write.
    var resumeCommand: String { CrewShell.resumeCommand(shim: shim.path) }
    /// What a person pastes in Terminal to pin the login. The folder goes after it.
    var pinCommand: String? { project.map { CrewShell.pinCommand(project: $0, shim: shim.path) } }
    var project: String? { agents.project }
    var needsYou: [CrewTask] { tasks.filter(\.needsYou) }
    var depth: CrewDepth { prefs.depth }
    /// How a task that you type tells you it is done. The app reads it when the result lands.
    var tellMe: CrewTellMe { prefs.tellMe }

    /// The plan that this app holds, which a run of its own asked about.
    var heldPlanID: String? { runs.pending?.taskID }

    /// The projects to choose from: the one in use, the folders added, then those the events
    /// have shown.
    var projects: [String] {
        var list: [String] = []
        for path in (project.map { [$0] } ?? []) + prefs.projects + agents.knownProjects where !list.contains(path) {
            list.append(path)
        }
        return list
    }

    var setup: [CrewSetupStep] {
        [CrewSetupStep(kind: .claude, done: probe.claude),
         CrewSetupStep(kind: .kit, done: probe.kit != nil && CrewRuns.kitIsCurrent(probe.kitVersion), detail: probe.kit),
         CrewSetupStep(kind: .project, done: project != nil, detail: project.map(AgentSession.repoName(fromPath:))),
         CrewSetupStep(kind: .handOff, done: handOffAllowed)]
    }

    var stage: CrewStage {
        let task = focus
        let waiting = task.map { $0.state == .waiting || $0.id == runs.pending?.taskID } ?? false
        return Self.stage(setup: setup, running: runs.running != nil, external: external,
                          deciding: waiting ? task : nil, finished: waiting ? nil : task)
    }

    /// The order of the Stage: setup, running, external, deciding, finished, idle.
    nonisolated static func stage(setup: [CrewSetupStep], running: Bool, external: Bool,
                                  deciding: CrewTask?, finished: CrewTask?) -> CrewStage {
        if setup.contains(where: { !$0.done }) { return .setup(setup) }
        if running { return .running }
        if external { return .external }
        if let deciding { return .deciding(deciding) }
        if let finished { return .finished(finished) }
        return .idle
    }

    /// The task box takes typing, as the Stage is. A plan that waits has the Stage note for the answer, and a
    /// stop locks the box until Resume. A run that works leaves it open, so a person can write the next task
    /// while the Crew is busy: Send waits, the typing does not. A project with no pinned login locks it before any
    /// click, because `CrewRuns` refuses every start there (`notPinnedNotice`).
    nonisolated static func composerAcceptsTyping(stage: CrewStage, stopped: Bool, unpinned: Bool = false) -> Bool {
        if stopped || unpinned { return false }
        switch stage {
        case .idle, .running, .external, .finished: return true
        case .setup, .deciding: return false
        }
    }

    /// Where the Stage's plan pager stands. Nil unless two plans or more wait for the person.
    struct Pager: Equatable {
        /// Counted from 1, in the order of the task list.
        var position: Int
        var count: Int
        var previous: String?
        var next: String?

        var words: String { "\(position) of \(count)" }
    }

    nonisolated static func pager(needsYou: [CrewTask], shown: String) -> Pager? {
        guard needsYou.count >= 2, let index = needsYou.firstIndex(where: { $0.id == shown }) else { return nil }
        return Pager(position: index + 1, count: needsYou.count,
                     previous: index > 0 ? needsYou[index - 1].id : nil,
                     next: index + 1 < needsYou.count ? needsYou[index + 1].id : nil)
    }

    nonisolated static let approveHeldFirst = "Approve the plan this app holds first."

    /// Approve would have to drop the plan that this app holds and its card, so `CrewRuns.approveExisting`
    /// refuses it with `planWaits`. The Stage disables the button instead of offering it.
    nonisolated static func approveBlocked(held: String?, shown: String) -> Bool {
        held != nil && held != shown
    }

    /// Where the page puts the focus when the stage changes, with the text that the person already typed taken
    /// into account (`CrewFocus.target`). Read when the stage changes, never in a view body: a key press must
    /// not redraw the page.
    func focusTarget() -> CrewFocus? {
        var note = ""
        if case .deciding(let task) = stage { note = drafts.note(for: task.id) }
        return CrewFocus.target(stage: stage, stopped: isStopped, draft: drafts.draft, note: note)
    }

    /// Why Limits cannot change now. A change to `crew.json` during a run counts as a breach
    /// to the kit, so the app and the kit both refuse it.
    var lockReason: String? {
        if runs.running != nil { return "A task is running. Limits change after it ends." }
        if external { return "A run is working in this project. Limits change after it ends." }
        if isStopped {
            return stoppedByApp ? "Every Crew run is stopped. Resume to change limits."
                : "Every Crew run is stopped from a terminal. Resume it there to change limits."
        }
        return nil
    }

    /// "Set L3, running L2" when a demote lowered the level that runs.
    var levelNote: String? {
        guard let set = budget?.configuredLevel, let running = budget?.level, set != running else { return nil }
        return "Set \(set), running \(running)"
    }

    /// The final text of a task: its record, else what this app's last run printed.
    func answerText(for task: CrewTask) -> String? {
        if let text = task.record?.result, !text.isEmpty { return text }
        return task.id == lastTaskID ? runs.lastResult : nil
    }

    /// What the last run said when no task shows it: the kit refused it before it began.
    var runNotice: String? {
        runs.running == nil && lastTaskID == nil ? runs.lastResult : nil
    }

    /// The task of the last run this app made. A run that ended with no `crew_result` line (an
    /// error, a budget stop, a stop) names none, so it is the newest row of the ledger since it began.
    private var lastTaskID: String? {
        if let id = runs.lastTaskID { return id }
        guard runs.lastResult != nil, let started = runs.lastStartedAt else { return nil }
        return tasks.first { $0.at >= started }?.id
    }

    // MARK: Wiring

    @ObservationIgnored private let agents: CrewAgents
    @ObservationIgnored private let runs: CrewRuns
    @ObservationIgnored private let history: CrewHistory
    @ObservationIgnored private let cli: CrewCLI
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let home: URL
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let summaryDelay: Duration
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var summaryJob: Task<Void, Never>?
    /// Until when `inFlight` may be the run this app just ended. Nil once the ledger shows it closed.
    private var settlingUntil: Date?
    private var settling: Bool { settlingUntil.map { clock() < $0 } ?? false }

    private var shim: URL { agents.crewHome.appendingPathComponent("bin/crew") }

    /// The init pins the saved project on `agents` and sets the saved depth on `runs`, so the
    /// chord uses both while the page is closed.
    init(agents: CrewAgents, runs: CrewRuns, history: CrewHistory = CrewHistory(), cli: CrewCLI? = nil,
         defaults: UserDefaults = .standard,
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         now: @escaping () -> Date = Date.init,
         summaryDelay: Duration = .milliseconds(300)) {
        self.agents = agents
        self.runs = runs
        self.history = history
        self.cli = cli ?? CrewCLI(shim: agents.crewHome.appendingPathComponent("bin/crew"), home: home)
        self.defaults = defaults
        self.home = home
        self.clock = now
        self.summaryDelay = summaryDelay
        let saved = CrewPrefs.load(defaults)
        prefs = saved
        // shortcut: a few stat calls on the main actor, once, so the page never opens on a false
        // "not set up"; the poll probes off the main actor from then on.
        probe = Self.probe(shim: agents.crewHome.appendingPathComponent("bin/crew"), home: home)
        agents.pinnedProject = saved.project
        runs.depth = saved.depth
        runs.onEnd = { [weak self] in self?.runEnded() }
        // `CrewRuns.refusal()` reads STOP and the ledger itself at each click, because this page's poll
        // runs only while it shows. It needs only what the page alone knows.
        runs.settling = { [weak self] in self?.settling ?? false }
        runs.currentProject = { [weak self] in self?.project }
        runs.clock = now
    }

    // MARK: Lifecycle

    func start() {
        guard poll == nil else { return }
        onOpen?(true)
        poll = Task { [weak self] in
            await self?.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.pollSeconds))
                await self?.tick()
            }
        }
    }

    func stop() {
        poll?.cancel()
        poll = nil
        summaryJob?.cancel()
        summaryJob = nil
        // The poll that keeps this true is over: a run from a terminal that ends now would leave it stale.
        // `CrewRuns.refusal()` reads the ledger itself, and the next `start()` reads it again.
        inFlight = false
        onOpen?(false)
    }

    /// Everything that the poll does not read: on appear, and when the project changes.
    func refresh() async {
        await tick()
        async let limits: Void = refreshLimits()
        async let summary: Void = refreshSummary()
        _ = await (limits, summary)
    }

    /// One poll: what is installed, and the ledger and the task folders.
    func tick() async {
        let shim = self.shim, home = self.home
        let found = await Task.detached(priority: .utility) { Self.probe(shim: shim, home: home) }.value
        if found != probe { probe = found }
        if prefs.project == nil, let current = agents.project { selectProject(current) }
        if let project { await readHistory(project) }
    }

    nonisolated static func probe(shim: URL, home: URL) -> Probe {
        let installed = FileManager.default.isExecutableFile(atPath: shim.path)
        return Probe(claude: ConnectedTool.locate(.claudeCode, home: home) != nil,
                     kit: installed ? ConnectedTool.displayPath(shim.path, home: home) : nil,
                     kitVersion: installed ? CrewRuns.kitVersion(shim: shim) : nil)
    }

    private func readHistory(_ project: String) async {
        // A plan that this app took while the read ran may be newer than the read, so only a plan that
        // it already held before the read is checked against it.
        let held = runs.pending?.taskID
        let snapshot = await history.read(project: project, dismissed: Set(prefs.dismissed), now: clock())
        guard project == self.project else { return }  // the project changed during the read
        if snapshot.tasks != tasks { tasks = snapshot.tasks }
        if let held, runs.pending?.taskID == held { runs.reconcile(snapshot.tasks, project: project) }
        if snapshot.inFlight != inFlight { inFlight = snapshot.inFlight }
        if settlingUntil != nil, !snapshot.inFlight || !settling { settlingUntil = nil }
    }

    /// A run this app started is over (`CrewRuns.onEnd`): the Stage shows it at once, the ledger is
    /// read now and the limits again. The kit's own row may land after this read, so `external`
    /// ignores an open reserve for `settleSeconds`.
    private func runEnded() {
        selectedTaskID = nil
        settlingUntil = clock().addingTimeInterval(Self.settleSeconds)
        job = Task { [weak self] in
            guard let self else { return }
            if let project { await readHistory(project) }
            await refreshLimits()
        }
    }

    // MARK: Project and depth

    func selectProject(_ path: String) {
        guard path != prefs.project else { return }
        update { $0.project = path }
        agents.pinnedProject = path
        tasks = []
        inFlight = false
        settlingUntil = nil
        budget = nil
        taskCap = nil
        depthSummary = nil
        notice = nil
        limitsError = nil
        selectedTaskID = nil
        guard poll != nil else { return }
        job = Task { [weak self] in await self?.refresh() }
    }

    /// Add a folder that has a Crew, and work in it. Nil when it went, else why not.
    func addProject(_ path: String) -> String? {
        let folder = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        guard FileManager.default.fileExists(atPath: folder + "/.crew/crew.json") else {
            return "This folder has no .crew/crew.json. Run crew init there first."
        }
        update { if !$0.projects.contains(folder) { $0.projects.append(folder) } }
        selectProject(folder)
        return nil
    }

    func setDepth(_ depth: CrewDepth) {
        update { $0.depth = depth }
        applyDepth()
        scheduleSummary()
    }

    /// Never locked: a person may set Quiet while a run works. It changes how the next end is shown.
    func setTellMe(_ tellMe: CrewTellMe) {
        update { $0.tellMe = tellMe }
    }

    /// A kit that rejects the flags runs Standard, and the saved choice stays for when it is updated.
    private func applyDepth() {
        let effective = kitOutdated ? CrewDepth.standard : prefs.depth
        if runs.depth != effective { runs.depth = effective }
    }

    private func update(_ change: (inout CrewPrefs) -> Void) {
        var next = prefs
        change(&next)
        guard next != prefs else { return }
        prefs = next
        next.save(defaults)
    }

    // MARK: Tasks

    /// The task the Stage is about: the one picked, else the plan that waits, else the last answer.
    private var focus: CrewTask? {
        guard let id = selectedTaskID ?? runs.pending?.taskID ?? lastTaskID else { return nil }
        if let task = tasks.first(where: { $0.id == id }) { return task }
        // The ledger row of a plan that just came is not read yet.
        guard let pending = runs.pending, pending.taskID == id else { return nil }
        return CrewTask(id: id, project: pending.project, title: String(pending.task.prefix(200)),
                        state: .waiting, at: clock(), costUSD: 0, runCount: 1)
    }

    /// Send a new task. `CrewRuns.start` refuses it while a plan waits, a run works, or every run is stopped.
    func send(_ text: String) {
        notice = nil
        if let project {
            if let refusal = runs.start(text, project: project) { notice = refusal } else { selectedTaskID = nil }
        } else {
            notice = Self.chooseProject
        }
    }

    /// Send what is in the task box. A task that went is cleared and kept for the Up arrow. One that was
    /// refused stays in the box.
    func sendDraft() {
        let text = drafts.draft
        send(text)
        guard notice == nil else { return }
        drafts.lastSent = text.trimmingCharacters(in: .whitespacesAndNewlines)
        drafts.draft = ""
    }

    /// Approve the plan the Stage shows. A note goes with it as the answer to the open question. `taskID`
    /// is the plan the button showed: a click acts on that plan only, never on a focus that a poll changed.
    func approve(note: String = "", taskID: String? = nil) {
        notice = nil
        guard let task = focus, taskID == nil || taskID == task.id,
              task.state == .waiting || task.id == runs.pending?.taskID else { return }
        if project == nil { notice = Self.chooseProject; return }
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        var refusal: String?
        if runs.pending?.taskID == task.id {
            refusal = runs.approvePending(answer: text)
        } else if let goal = task.plan?.goal ?? task.plan?.title {
            refusal = runs.approveExisting(taskID: task.id, project: task.project, goal: goal, answer: text)
        } else {
            refusal = Self.noPlan
        }
        if let refusal { notice = refusal; return }
        update { $0.restore(task.id) }
        drafts.clearNote(for: task.id)
        selectedTaskID = nil
    }

    /// Set the plan aside. The app writes nothing into the project: the choice is a pref.
    func notNow() {
        guard let task = focus, task.state == .waiting || task.id == runs.pending?.taskID else { return }
        if runs.pending?.taskID == task.id { runs.forgetPending() }
        update { $0.dismiss(task.id) }
        drafts.clearNote(for: task.id)
        if let index = tasks.firstIndex(where: { $0.id == task.id }), tasks[index].needsYou { tasks[index].needsYou = false }
        selectedTaskID = nil
    }

    /// Stop the run this app started. A run from a terminal stops with `stopAll`.
    func stopRun() { runs.cancel() }

    func stopAll() { agents.stopAll() }

    /// Lift the STOP that this app wrote. False, and nothing removed, for a STOP that it did not write.
    @discardableResult
    func resume() -> Bool { agents.resumeAll() }

    // MARK: Limits

    func setAutonomy(_ level: CrewAutonomy) {
        guard let project, lockReason == nil else { return }
        limitsError = nil
        job = Task { [weak self] in
            guard let self else { return }
            let result = await cli.run(["autonomy", level.rawValue], in: project, person: true)
            note(result)
            await refreshLimits()
            guard project == self.project else { return }
            if result.status != 0 {
                limitsError = result.refusal ?? "The level was not changed."
            } else if let set = budget?.configuredLevel, set != level.rawValue {
                limitsError = "Set \(level.rawValue), but the kit reports \(set)."
            }
        }
    }

    func setTaskCap(_ usd: Double) {
        guard let project, lockReason == nil else { return }
        let cap = (usd * 100).rounded() / 100
        limitsError = nil
        job = Task { [weak self] in
            guard let self else { return }
            let result = await cli.run(["config", "set", "task_cap_usd", String(format: "%.2f", cap), "--json"],
                                       in: project, person: true)
            note(result)
            let set = result.decode(CrewBudget.SetResult.self)
            await refreshLimits()
            guard project == self.project else { return }
            if result.status != 0 || set?.ok == false {
                limitsError = set?.error ?? result.refusal ?? "The cap was not changed."
            } else if let value = taskCap?.value, abs(value - cap) > 0.005 {
                limitsError = String(format: "Set $%.2f, but the kit reports $%.2f.", cap, value)
            }
        }
    }

    func refreshLimits() async {
        guard let project else { return }
        async let budgetCall = cli.run(["budget", "--json"], in: project)
        async let configCall = cli.run(["config", "get", "--json"], in: project)
        let (budgetResult, configResult) = await (budgetCall, configCall)
        guard project == self.project else { return }
        if let value = budgetResult.decode(CrewBudget.self), value != budget { budget = value }
        if configResult.rejectsFlag {
            note(configResult)
            if taskCap != nil { taskCap = nil }
        } else if let config = configResult.decode(CrewBudget.Config.self) {
            if kitOutdated { kitOutdated = false; applyDepth() }
            if config.taskCap != taskCap { taskCap = config.taskCap }
        }
    }

    /// A call that the kit rejects as unknown means the installed kit is older than this app.
    private func note(_ result: CrewCLI.Result) {
        guard result.rejectsFlag, !kitOutdated else { return }
        kitOutdated = true
        applyDepth()
    }

    // MARK: The summary line

    private func scheduleSummary() {
        summaryJob?.cancel()
        summaryJob = Task { [weak self, summaryDelay] in
            try? await Task.sleep(for: summaryDelay)
            guard !Task.isCancelled else { return }
            await self?.refreshSummary()
        }
    }

    /// `crew run --dry-run` runs the kit's own preflight and prints the argv it would start.
    func refreshSummary() async {
        guard let project else { return }
        let depth = prefs.depth
        let result = await cli.run(["run", "--dry-run"] + depth.flags + ["preview"], in: project)
        guard project == self.project, depth == prefs.depth else { return }
        note(result)
        let text = result.rejectsFlag ? nil : Self.summary(depth: depth, result: result)
        if text != depthSummary { depthSummary = text }
    }

    /// Line 1 of a dry run is the argv as JSON. The summary names the model, the effort and the
    /// dollar cap in it. A run that the kit refuses gives its `crew:` line.
    nonisolated static func summary(depth: CrewDepth, result: CrewCLI.Result) -> String? {
        guard result.status == 0 else { return result.refusal }
        guard let line = result.text.components(separatedBy: "\n").first(where: { $0.hasPrefix("[\"") }),
              let argv = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String]
        else { return nil }
        func value(_ flag: String) -> String? {
            argv.firstIndex(of: flag).flatMap { argv.indices.contains($0 + 1) ? argv[$0 + 1] : nil }
        }
        var parts = [depth.title]
        if let model = value("--model") {
            parts.append([model.capitalized, value("--effort")].compactMap { $0 }.joined(separator: " "))
        }
        // "this run": the cap of a task is the sum of its runs, and the kit lowers a run's stop to keep a reserve.
        if let cap = value("--max-budget-usd") { parts.append("this run stops at $" + cap) }
        return parts.joined(separator: " \u{B7} ")
    }

    // MARK: Snapshots

    func seedForSnapshot(
        probe: Probe = Probe(claude: true, kit: "~/.crew/bin/crew"), tasks: [CrewTask] = [], inFlight: Bool = false,
        budget: CrewBudget? = nil, taskCap: CrewBudget.Cap? = nil, depthSummary: String? = nil,
        kitOutdated: Bool = false, selectedTaskID: String? = nil, notice: String? = nil
    ) {
        self.probe = probe
        self.tasks = tasks
        self.inFlight = inFlight
        self.budget = budget
        self.taskCap = taskCap
        self.depthSummary = depthSummary
        self.kitOutdated = kitOutdated
        self.selectedTaskID = selectedTaskID
        self.notice = notice
    }
}
