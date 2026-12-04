import SwiftUI

/// The Crew console: one page with one loop. Say a task, watch it, decide, review it and find it
/// again. The composer sits above the Stage (under it while a plan waits, where it is the note for
/// Approve), which shows the one state that matters, and a right column holds the task list and the limits. Under 860 pt the columns stack. Before the Crew can
/// run, the page is the setup list alone.
///
/// Every start, stop and answer goes through `CrewConsole`, and so through `CrewRuns`, the paths
/// that the chord and the rail use: the page adds no second way to run.
struct CrewConsoleView: View {
    let state: AppState
    let console: CrewConsole
    /// What the snapshot renderer needs: a plan drawn open, and a task already typed.
    var planOpenAtStart = false
    @Environment(\.isSnapshot) private var isSnapshot
    @State private var draft: String
    @State private var note = ""

    init(state: AppState, console: CrewConsole, planOpenAtStart: Bool = false, initialDraft: String = "") {
        self.state = state
        self.console = console
        self.planOpenAtStart = planOpenAtStart
        _draft = State(initialValue: initialDraft)
    }

    private var crew: CrewAgents { state.agents.crew }
    private var runs: CrewRuns { state.agents.crewRuns }
    private var leadName: String? { crew.team.first { $0.identity.role == .lead }?.identity.name }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xl) {
            if case .setup = console.stage {
                CrewSetupStage(console: console, state: state)
            } else {
                CrewHeaderStrip(console: console)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: Theme.Space.xl) {
                        main
                        side.frame(width: 330).frame(maxHeight: .infinity, alignment: .top)
                    }
                    // `idealWidth` keeps the first layout's fit test at 860: a long answer line would
                    // otherwise make its ideal width wider than the window and stack the columns.
                    .frame(minWidth: 860, idealWidth: 860, maxWidth: .infinity)
                    // Between 620 and 860 pt the tasks and the limits sit side by side under the main column.
                    VStack(alignment: .leading, spacing: Theme.Space.xl) {
                        main
                        HStack(alignment: .top, spacing: Theme.Space.xl) {
                            taskList.frame(maxWidth: .infinity, alignment: .top)
                            limits.frame(maxWidth: .infinity, alignment: .top)
                        }
                    }
                    .frame(minWidth: 620, idealWidth: 620, maxWidth: .infinity)
                    VStack(alignment: .leading, spacing: Theme.Space.xl) {
                        main
                        side
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            console.handOffAllowed = state.crewHandOffAllowed
            if !isSnapshot { console.start() }
        }
        .onDisappear { if !isSnapshot { console.stop() } }
        .onChange(of: state.crewHandOffAllowed) { _, allowed in console.handOffAllowed = allowed }
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xl) {
            // While a plan waits the box is the note for Approve, so it sits under the plan, by the button.
            if !isDeciding { composer }
            CrewStageView(
                console: console, team: crew.team, running: runs.running, since: runs.runningSince,
                question: question, note: $note, planOpenAtStart: planOpenAtStart, runAgain: { draft = $0 })
            if isDeciding { composer }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var composer: some View {
        CrewComposer(
            console: console, leadName: leadName, draft: $draft, note: $note, lockedBy: lockedBy,
            noteMode: isDeciding, primary: sendIsPrimary, send: send)
    }

    private var side: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xl) {
            taskList
            limits
        }
    }

    private var taskList: some View { CrewTaskList(console: console, locked: isWorking) }
    private var limits: some View { CrewLimitsCard(console: console) }

    // MARK: What the composer and the Stage share

    private var isWorking: Bool {
        switch console.stage {
        case .running, .external: return true
        default: return false
        }
    }

    private var isDeciding: Bool {
        if console.isStopped { return false }
        if case .deciding = console.stage { return true }
        return false
    }

    /// Why the task box does nothing now.
    private var lockedBy: String? {
        if console.isStopped { return console.stoppedText }
        switch console.stage {
        case .running: return "\(leadName ?? "The Crew") is working. Your draft waits here."
        case .external: return "A run from a terminal works in this project."
        default:
            if console.project == nil { return "Choose a project first." }
            // While a plan waits the box is the note, and a refused Approve says why on the Stage.
            return console.pin == .unset && !isDeciding ? CrewConsole.unpinnedText : nil
        }
    }

    /// One primary button for the page: Resume while stopped, Approve while a plan waits, else Send.
    private var sendIsPrimary: Bool { !console.isStopped && !isDeciding }

    /// The question of a run that this app started, while its plan file is not read yet.
    private var question: String? {
        if case .choice(let choice)? = runs.card { return choice.primary?.text }
        return nil
    }

    private func send() {
        console.send(draft)
        if console.notice == nil { draft = "" }
    }
}
