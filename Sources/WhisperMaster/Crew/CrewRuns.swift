import Foundation
import Observation

/// The Crew tasks this app starts: `crew run` in a Crew project, the question a run
/// stopped on, and the answer that continues it. The rail (`CrewAgents`) shows the
/// agents at work; this class owns the runs.
///
/// - One run at a time, because the crew has one writer.
/// - A run that ends with `needs_approval` becomes `pending` and raises a choice card
///   (`ask`). **Approve and continue** starts the same task again with
///   `--task-id <id> --approved`, a note from the console added to the task text. It is the
///   only way `--approved` goes out: a task handed off while the run waits starts nothing
///   (`planWaits`), so a spoken word can never approve a plan. **Not now** drops it. **Skip**
///   only hides the card; a click on a Crew face shows it again, so with the faces off the Coding
///   tab is the way back to it.
/// - Every start passes `refusal()`: the console, the voice hand-off and the notch card. It reads the
///   STOP files and the ledger at the click, not from the console's poll, which runs only while the Coding
///   page shows. An Approve reads the ledger too, and drops a plan that no longer waits. Two steps come last.
///   One is the kit floor (`minKit`): a kit below it may start Claude on the default login, so no start,
///   approval or hand-off goes out on it. The other is the login pin: a project whose `crew.json` names no
///   `budget.config_dir` starts nothing, because Claude would then run on whatever login the shell has.
/// - Every other result goes to `onResult` with the `spoken` flag of its run. The app decides the route
///   (`CrewTellMe`): a task you spoke answers on the notch and aloud, a task you typed does what Tell me says.
///   A refusal of a notch Approve and a click on a face go to `onNotice`, which always shows on the notch
///   and never speaks. `spoken` stays with the run through a plan and its Approve.
/// - `depth` adds flags to a new run. `cancel()` stops the run in flight, and the run
///   reports nothing.
///
/// The task goes to `crew run` in a file (`--file`), never on a command line, and the
/// child gets a fixed environment, never this app's own.
@MainActor
@Observable
final class CrewRuns {
    struct Run: Equatable, Sendable {
        var task: String
        var project: String
        var taskID: String?
        /// The person said the task out loud (the chord's `delegate_task`). A typed task, and a task that a
        /// terminal made (`approveExisting`), are not spoken.
        var spoken = false
    }

    /// What one `crew run` printed: the final text on stdout, the `crew:` lines on stderr.
    struct Output: Equatable, Sendable {
        var status: Int32
        var stdout: String
        var stderr: String
    }

    typealias Launcher = @Sendable (_ arguments: [String], _ folder: String,
                                    _ environment: [String: String]) async -> Output
    /// A launcher that also gets the handle of its own run, which `cancel` signals.
    private typealias ChildLauncher = @Sendable ([String], String, [String: String], RunChild) async -> Output

    /// The text of a cancelled run.
    nonisolated static let stopped = "Stopped"

    nonisolated static let approve = "Approve and continue"
    nonisolated static let notNow = "Not now"
    nonisolated static let busy = "The Crew is still on the last task, so this one wasn't sent."
    nonisolated static let notInstalled = "Crew is not installed on this Mac, so nothing was sent."
    nonisolated static let planWaits = "The Crew has a plan that waits for you, so nothing was started. "
        + "Approve or decline it in the Coding tab, or on the notch card while it shows."
    nonisolated static let planGone = "That plan is no longer waiting."
    /// Voice and the notch read this aloud, so it holds no command. The Coding tab shows the way to resume.
    nonisolated static let allStoppedNotice = "Every Crew run is stopped, so nothing was sent. The Coding tab says how to resume."
    /// Also read aloud, so it holds no command. The Coding tab has the one to copy.
    nonisolated static let notPinnedNotice = "This project does not choose a Claude login, so nothing was sent. "
        + "The Coding tab says how to set one."
    nonisolated static let projectStoppedNotice = "This project's Crew is stopped by a STOP file in its .crew folder. "
        + "Run crew resume in the project first."
    nonisolated static let terminalRunNotice = "A run from a terminal is working in this project."
    /// The oldest kit that a run may start on: 0.2.0 has `budget.config_dir`, which pins the Claude login.
    /// Raise it together with the kit's `__version__`. The text holds no command, because voice and the
    /// notch read it aloud; the Coding tab's setup row says how to reinstall.
    nonisolated static let minKit = "0.2.0"
    nonisolated static let kitOldNotice = "The Crew kit is older than this app needs, so nothing was sent. "
        + "Reinstall the kit: the Coding tab says how."

    /// The run in flight.
    private(set) var running: Run?
    /// The run that stopped on a question and waits for the owner.
    private(set) var pending: Run?
    /// The card on the notch for `pending`. Nil while hidden.
    private(set) var ask: AgentAsk?
    /// The last final text, for a click on a face.
    private(set) var lastResult: String?
    /// The task that `lastResult` answers. Nil when the run named none: the kit refused it, or the
    /// lead ended with no `crew_result` line.
    private(set) var lastTaskID: String?
    /// When the last run began, for a console that matches the run to its row in the ledger.
    private(set) var lastStartedAt: Date?
    /// What the next new run asks of the lead. The console sets it, and the chord uses it too.
    var depth = CrewDepth.standard

    /// A run is over, by its end or by `cancel()`. The console reads the ledger at once.
    @ObservationIgnored var onEnd: (@MainActor () -> Void)?
    /// What only the console knows, for `refusal()`. `settling`: the run that this app just ended may still
    /// show as open in the ledger for a moment, and is not a run from a terminal. `currentProject`: the
    /// project that the voice hand-off asks about, which has no project of its own to give. A bare
    /// controller (a test) has neither: nothing settles and no project is asked about.
    @ObservationIgnored var settling: @MainActor () -> Bool = { false }
    @ObservationIgnored var currentProject: @MainActor () -> String? = { nil }
    /// The time that `refusal()` judges a reserve by. The console's clock, so a test moves both.
    @ObservationIgnored var clock: () -> Date = Date.init
    /// A run ended: the task, the final text, where it came from, and whether the task was spoken. The
    /// app routes it by `CrewTellMe`.
    @ObservationIgnored var onResult: ((_ task: String, _ text: String, _ from: String, _ spoken: Bool) -> Void)?
    /// A line for the person that always shows on the notch and never speaks: why a notch Approve was
    /// refused, and the last result after a click on a face.
    @ObservationIgnored var onNotice: ((_ task: String, _ text: String, _ from: String) -> Void)?
    /// The run's work, so a test can wait for it.
    @ObservationIgnored private(set) var job: Task<Void, Never>?

    /// The question `pending` waits on, also while the notch card is hidden. The
    /// Coding tab shows it.
    private(set) var card: AgentAsk?
    /// When `running` started.
    private(set) var runningSince: Date?
    @ObservationIgnored private let crewHome: URL
    @ObservationIgnored private let home: URL
    @ObservationIgnored private let launch: ChildLauncher
    @ObservationIgnored private let interrupt: (@Sendable () -> Void)?
    /// The handle of the run in flight. One for each run, so a cancelled run that is still
    /// stopping can neither stop the next run nor lose it.
    @ObservationIgnored private var child = RunChild()
    /// Moves on each start and each cancel, so a run that was cancelled reports nothing.
    @ObservationIgnored private var token = 0

    /// `cancel` stands in for the signal to the child, so a test sees the call.
    init(crewHome: URL = CrewAgents.defaultHome(),
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         launch: Launcher? = nil,
         cancel: (@Sendable () -> Void)? = nil) {
        self.crewHome = crewHome
        self.home = home
        if let launch {
            self.launch = { arguments, folder, environment, _ in await launch(arguments, folder, environment) }
        } else {
            self.launch = { await CrewRuns.runProcess($0, $1, $2, child: $3) }
        }
        self.interrupt = cancel
    }

    private var shim: URL { crewHome.appendingPathComponent("bin/crew") }

    // MARK: Actions

    /// Start `task` in `project`. While a plan waits it starts nothing: a new task is not an
    /// answer, and only `approvePending` passes `--approved`. `spoken` is true only for the voice
    /// hand-off. Nil when it went, else why not.
    func start(_ task: String, project: String, spoken: Bool = false) -> String? {
        let text = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "The task is empty." }
        if let refusal = startRefusal(project: project) { return refusal }
        begin(Run(task: text, project: project, spoken: spoken), answer: nil)
        return nil
    }

    /// Approve the plan this app holds, from the console or the card on the notch: the only start
    /// that sends `--approved` for it. A note is the answer to its open question. Nil when it went,
    /// else why not. A refusal keeps the plan, and a plan that the ledger shows finished (a terminal
    /// approved it) is dropped: Approve would run a finished task again.
    func approvePending(answer: String? = nil) -> String? {
        guard let waiting = pending else { return Self.planGone }
        if running != nil { return Self.busy }
        let truth = look(at: waiting.project)
        reconcile(truth.ledger.tasks, project: waiting.project)
        guard pending != nil else { return Self.planGone }
        if let refusal = check(truth) { return refusal }
        let note = answer?.trimmingCharacters(in: .whitespacesAndNewlines)
        begin(waiting, answer: note?.isEmpty == false ? note : nil)
        return nil
    }

    /// Approve a task that waits on its plan and that this app did not start, for example
    /// one from a terminal. `goal` is the plan's Goal, which stands for the task text. Nil
    /// when it went, else why not.
    func approveExisting(taskID: String, project: String, goal: String, answer: String? = nil) -> String? {
        let text = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "The task is empty." }
        // The plan this app holds and its card would be dropped.
        if let waiting = pending, waiting.taskID != taskID { return Self.planWaits }
        if let refusal = refusal(project: project) { return refusal }
        let note = answer?.trimmingCharacters(in: .whitespacesAndNewlines)
        begin(Run(task: text, project: project, taskID: taskID), answer: note?.isEmpty == false ? note : nil)
        return nil
    }

    /// Stop the run in flight: SIGINT to `crew run`, which ends it as stopped and writes its
    /// row. The run is over at once for the app, reports nothing and speaks nothing.
    func cancel() {
        guard let run = running else { return }
        token += 1
        running = nil
        runningSince = nil
        lastResult = Self.stopped
        lastTaskID = run.taskID
        if let interrupt { interrupt() } else { child.interrupt() }
        onEnd?()
    }

    /// Answer the card, on the notch or in the Coding tab. An empty selection is Skip:
    /// the run keeps waiting. A refused Approve keeps the plan and says why on the notch.
    func answer(_ choice: AgentChoice, selected: [String]) {
        guard choice.requestID == card?.requestID, let waiting = pending else { return }
        ask = nil
        switch selected.first {
        case Self.approve?:
            if let refusal = approvePending() { onNotice?(waiting.task, refusal, Self.from(waiting)) }
        case Self.notNow?:
            forgetPending()
        default:
            break
        }
    }

    /// The ledger shows that the plan this app holds is no longer waiting: it ran, ended or was set
    /// aside (a terminal approved it, say). Approve would run a finished task again, so the plan and
    /// its card go. A task the ledger does not list yet is left alone.
    func reconcile(_ tasks: [CrewTask], project: String) {
        guard let waiting = pending, waiting.project == project,
              let task = tasks.first(where: { $0.id == waiting.taskID }), !task.needsYou else { return }
        forgetPending()
    }

    /// Drop the plan that waits and its card.
    func forgetPending() {
        pending = nil
        ask = nil
        card = nil
    }

    /// A click on a face: the waiting question again, else the last result.
    func showLast() {
        if pending != nil, let card {
            ask = card
        } else if let lastResult, let onNotice {
            onNotice("", lastResult, "Crew")
        }
    }

    func seedForSnapshot(running run: Run) {
        running = run
        runningSince = Date()
    }

    func seedForSnapshot(waiting: Run, question: String, lastResult: String) {
        pending = waiting
        card = Self.card(for: waiting, question: question, from: "Crew")
        self.lastResult = lastResult
    }

    // MARK: One run

    private func begin(_ run: Run, answer: String?) {
        forgetPending()
        running = run
        runningSince = Date()
        lastStartedAt = runningSince
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("crew-task-\(UUID().uuidString).txt")
        let text = Self.taskText(run, answer: answer)
        do {
            try text.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            finish(run, Output(status: -1, stdout: "", stderr: "crew: cannot write the task file"), token: token)
            return
        }
        let arguments = Self.arguments(shim: shim.path, taskFile: file.path, taskID: run.taskID, depth: depth)
        let environment = Self.environment(home: home, claude: ConnectedTool.locate(.claudeCode, home: home))
        let launch = self.launch
        let child = RunChild()
        self.child = child
        token += 1
        let mine = token
        job = Task { [weak self] in
            let output = await launch(arguments, run.project, environment, child)
            try? FileManager.default.removeItem(at: file)
            self?.finish(run, output, token: mine)
        }
    }

    /// The one check every start passes, the console's, the voice hand-off's and the notch card's:
    /// one writer, no STOP, no run from a terminal, a kit that is there. Nil when a run may begin.
    /// `project` is the one the task goes to, else the console's.
    func refusal(project: String? = nil) -> String? {
        if running != nil { return Self.busy }
        return check(look(at: project ?? currentProject()))
    }

    /// `refusal()`, and a plan that waits: a new task never answers for the person. A plan that the
    /// ledger shows finished no longer waits, so it goes first.
    func startRefusal(project: String? = nil) -> String? {
        if let waiting = pending {
            reconcile(CrewHistory.peek(project: waiting.project, now: clock()).tasks, project: waiting.project)
            if pending != nil { return Self.planWaits }
        }
        return refusal(project: project)
    }

    /// What the disk says at the click. The console reads it only while the Coding page shows, and the
    /// voice hand-off and the notch Approve come with that page closed, so a start reads it itself: the
    /// two STOP files (the app's own `crewHome`, which `CREW_HOME` moves, and the project's), the
    /// ledger, once, through `CrewHistory`, and the project's login pin.
    /// shortcut: two `stat` calls and a read of the last 64 KiB of the ledger (`CrewHistory.peek`) on the main
    /// actor, 4 ms in a debug build, for one click; move it behind an async start if a start ever runs in a loop.
    private struct Truth {
        var stop: String?
        var ledger = CrewHistorySnapshot()
        var pin = CrewPin.unknown
    }

    private func look(at project: String?) -> Truth {
        var truth = Truth()
        let files = FileManager.default
        if files.fileExists(atPath: CrewReader.stopURL(crewHome).path) {
            truth.stop = Self.allStoppedNotice
        } else if let project, files.fileExists(atPath: URL(fileURLWithPath: project).appendingPathComponent(".crew/STOP").path) {
            truth.stop = Self.projectStoppedNotice
        }
        if let project {
            truth.ledger = CrewHistory.peek(project: project, now: clock())
            // An unreadable file is `.unknown`: the kit refuses on its own then. Only a file that names no login refuses here.
            truth.pin = CrewPin.read(files.contents(atPath: project + "/.crew/crew.json"))
        }
        return truth
    }

    /// The one function behind every start and every Approve, so the kit floor sits here and nowhere else.
    private func check(_ truth: Truth) -> String? {
        if let stop = truth.stop { return stop }
        if truth.ledger.inFlight && !settling() { return Self.terminalRunNotice }
        guard FileManager.default.isExecutableFile(atPath: shim.path) else { return Self.notInstalled }
        guard Self.kitIsCurrent(Self.kitVersion(shim: shim)) else { return Self.kitOldNotice }
        return truth.pin == .unset ? Self.notPinnedNotice : nil
    }

    private func finish(_ run: Run, _ output: Output, token: Int) {
        guard token == self.token else { return }  // cancelled, or a newer run began
        defer { onEnd?() }
        running = nil
        runningSince = nil
        let result = CrewResult(output: output.stdout)
        let from = Self.from(run)
        // A continued run keeps the id it was given; the lead's own line only names a new task's.
        let taskID = run.taskID ?? result.taskID
        if result.word == "needs_approval", let id = taskID {
            // `spoken` goes with the plan, so a task you said out loud still answers aloud after Approve.
            let waiting = Run(task: run.task, project: run.project, taskID: id, spoken: run.spoken)
            let plan = try? String(contentsOfFile: run.project + "/.crew/tasks/\(id)/plan.md", encoding: .utf8)
            // A gate plan asks an open question; a fast-path plan only states its goal.
            let question = plan.flatMap { Self.section("Open question", inPlan: $0) }
                ?? plan.flatMap { Self.section("Goal", inPlan: $0) }.map { "Approve this plan?\n" + $0 }
                ?? Self.firstParagraph(result.text)
                ?? "The Crew has a plan for this task and waits for your approval."
            pending = waiting
            card = Self.card(for: waiting, question: question, from: from)
            ask = card
            return
        }
        let text = result.text.isEmpty ? Self.failureLine(output) : result.text
        lastResult = text
        lastTaskID = taskID
        onResult?(run.task, text, from, run.spoken)
    }

    // MARK: Pure parts

    /// The version of the installed kit, read from the shim, which `crew install` writes as
    /// `exec <python> -I "$HOME/.crew/kit/<version>/bin/crew" "$@"` (an absolute path for another
    /// `CREW_HOME`). No process starts. Nil when the shim names no version, which counts as old.
    nonisolated static func kitVersion(shim: URL) -> String? {
        guard let text = try? String(contentsOf: shim, encoding: .utf8),
              let pattern = try? NSRegularExpression(pattern: #"kit/([0-9][0-9A-Za-z.+-]*)/bin/crew"#),
              let match = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let found = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[found])
    }

    /// True at `minKit` and above, compared as numbers (0.10.0 is above 0.9.0).
    nonisolated static func kitIsCurrent(_ version: String?) -> Bool {
        guard let version else { return false }
        return version.compare(minKit, options: .numeric) != .orderedAscending
    }

    /// The task text for `crew run`. A continued run says it was approved and carries
    /// the owner's answer.
    nonisolated static func taskText(_ run: Run, answer: String?) -> String {
        guard run.taskID != nil else { return run.task }
        var text = run.task + "\n\nThe owner approved this task in the Typing.sucks app."
        if let answer { text += "\nThe owner's answer to the open question: " + answer }
        return text
    }

    nonisolated static func arguments(shim: String, taskFile: String, taskID: String?,
                                      depth: CrewDepth = .standard) -> [String] {
        var arguments = [shim, "run", "--quiet"] + (taskID == nil ? depth.flags : depth.continuedFlags)
        arguments += ["--file", taskFile]
        if let taskID { arguments += ["--task-id", taskID, "--approved"] }
        return arguments
    }

    /// The child's whole environment. An app started from Finder has launchd's PATH,
    /// which has neither `claude` nor the project tools, and this app's own
    /// environment may carry keys a terminal set.
    nonisolated static func environment(
        home: URL, claude: URL?,
        inherited: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment = ["HOME": home.path, "PATH": path(home: home),
                           "LANG": inherited["LANG"] ?? "en_US.UTF-8"]
        for key in ["USER", "LOGNAME", "SHELL", "TMPDIR"] {
            if let value = inherited[key] { environment[key] = value }
        }
        if let claude { environment["CREW_CLAUDE_BIN"] = claude.path }
        return environment
    }

    nonisolated static func path(home: URL) -> String {
        var folders = [".crew/bin", ".local/bin", "Library/pnpm/bin"].map { home.appendingPathComponent($0).path }
        // shortcut: the newest nvm Node, not the user's nvm default; read the login
        // shell's PATH if a project needs another Node.
        let nvm = home.appendingPathComponent(".nvm/versions/node")
        if let newest = (try? FileManager.default.contentsOfDirectory(atPath: nvm.path))?
            .filter({ $0.hasPrefix("v") })
            .max(by: { $0.compare($1, options: .numeric) == .orderedAscending }) {
            folders.append(nvm.appendingPathComponent(newest).appendingPathComponent("bin").path)
        }
        folders += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        return folders.joined(separator: ":")
    }

    /// One `## <name>` section of a task's `plan.md`, or nil when it is missing, empty
    /// or says none.
    nonisolated static func section(_ name: String, inPlan plan: String) -> String? {
        var lines: [String] = []
        var inside = false
        for line in plan.components(separatedBy: "\n") {
            if line.hasPrefix("## ") {
                if inside { break }
                inside = line.trimmingCharacters(in: .whitespaces).lowercased() == "## " + name.lowercased()
                continue
            }
            if inside { lines.append(line) }
        }
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let bare = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return text.isEmpty || bare == "none" || bare == "none yet" ? nil : text
    }

    /// The first paragraph of a final text, without the terminal commands the lead
    /// prints for a person at a terminal.
    nonisolated static func firstParagraph(_ text: String) -> String? {
        let kept = text.components(separatedBy: "\n").filter { !$0.contains("crew run --task-id") }
        let paragraph = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "\n\n").first?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (paragraph?.isEmpty ?? true) ? nil : paragraph
    }

    /// The last `crew:` line, for a run that printed no final text (stopped, over
    /// budget, refused before it started).
    nonisolated static func failureLine(_ output: Output) -> String {
        let line = output.stderr.components(separatedBy: "\n").last { $0.hasPrefix("crew: ") }
        if let line { return "The Crew stopped: " + line.dropFirst("crew: ".count) }
        return "The Crew run ended with no answer (exit \(output.status))."
    }

    nonisolated static func from(_ run: Run) -> String {
        "Crew · \(AgentSession.repoName(fromPath: run.project))"
    }

    /// The receiver's name on the approval card and in the tool result.
    nonisolated static func destination(project: String) -> String {
        "the Crew in \(AgentSession.repoName(fromPath: project))"
    }

    nonisolated static func card(for run: Run, question: String, from: String) -> AgentAsk {
        .choice(AgentChoice(
            requestID: "crew:" + (run.taskID ?? ""),
            questions: [.init(text: question, header: "Crew", multiSelect: false,
                              options: [approve, notNow])],
            context: from,
            isShed: true))
    }

    // MARK: The process

    /// Run `crew run` to its end. Both pipes are read to the end before the wait, or
    /// a full pipe would block the child. A process that outlived the child may hold stderr
    /// open for good, so the stderr read gets `stderrGrace` seconds after the child exits.
    nonisolated static func runProcess(_ arguments: [String], _ folder: String,
                                       _ environment: [String: String], child: RunChild,
                                       stderrGrace: TimeInterval = 2) async -> Output {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: arguments[0])
                process.arguments = Array(arguments.dropFirst())
                process.currentDirectoryURL = URL(fileURLWithPath: folder)
                process.environment = environment
                let out = Pipe(), err = Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    child.clear()
                    continuation.resume(returning: Output(
                        status: -1, stdout: "", stderr: "crew: \(error.localizedDescription)"))
                    return
                }
                child.set(process)
                let errData = PipeReader(err.fileHandleForReading)
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                child.clear()
                continuation.resume(returning: Output(
                    status: process.terminationStatus,
                    stdout: String(decoding: outData, as: UTF8.self),
                    stderr: String(decoding: errData.wait(grace: stderrGrace), as: UTF8.self)))
            }
        }
    }
}

/// The child of the run in flight, so `cancel()` on the main actor can reach it. A signal that
/// comes before the child exists is kept and sent when it does.
final class RunChild: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var interrupted = false

    func set(_ process: Process) {
        lock.lock()
        self.process = process
        let early = interrupted
        lock.unlock()
        if early { process.interrupt() }
    }

    func clear() {
        lock.lock()
        process = nil
        interrupted = false
        lock.unlock()
    }

    /// SIGINT to the shim, which `exec`s the runner: it stops its child and ends as `stopped`.
    func interrupt() {
        lock.lock()
        interrupted = true
        let process = self.process
        lock.unlock()
        if process?.isRunning == true { process?.interrupt() }
    }
}

/// Reads one pipe to its end on its own thread, keeping what arrives as it arrives.
private final class PipeReader: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let done = DispatchSemaphore(value: 0)

    init(_ handle: FileHandle) {
        DispatchQueue.global(qos: .utility).async {
            // `availableData` blocks until bytes come, and is empty at the end of the pipe.
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                self.lock.lock()
                self.data.append(chunk)
                self.lock.unlock()
            }
            self.done.signal()
        }
    }

    /// What was read, once the pipe ends or after `grace` seconds, whichever comes first. The thread
    /// that is still reading ends when the last process that holds the pipe does.
    func wait(grace: TimeInterval) -> Data {
        _ = done.wait(timeout: .now() + grace)
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// The last `{"crew_result": …}` line of a run's final text, and the text without it.
struct CrewResult: Equatable, Sendable {
    var word: String?
    var taskID: String?
    var text: String

    init(output: String) {
        var lines = output.components(separatedBy: "\n")
        if let index = lines.lastIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("{\"crew_result\"")
        }) {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] {
                word = object["crew_result"] as? String
                taskID = (object["task_id"] as? String).flatMap(CrewHistory.taskID)  // it becomes a path and an argument
            }
            lines.remove(at: index)
        }
        text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
