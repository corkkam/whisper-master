import SwiftUI

/// The Crew console: one page with one loop. Say a task, watch it, decide, review it and find it
/// again. The composer sits above the Stage and never moves: while a plan waits it is a locked row, and the
/// note for Approve is in the Stage. The Stage shows the one state that matters, and a right column holds the
/// task list and the limits. Under 860 pt the columns stack. Before the Crew can run, the page is the setup
/// list alone.
///
/// Every start, stop and answer goes through `CrewConsole`, and so through `CrewRuns`, the paths
/// that the chord and the rail use: the page adds no second way to run.
struct CrewConsoleView: View {
    let state: AppState
    let console: CrewConsole
    /// What the snapshot renderer needs: a plan drawn open.
    var planOpenAtStart = false
    @Environment(\.isSnapshot) private var isSnapshot
    /// Where the typing goes: the task box or the Stage note. The text is in `console.drafts`, which outlives
    /// this view. The focus does not: a page change, and a resize across 860 or 620 pt (`ViewThatFits` builds
    /// `main` again), drop it. The page sets it on appear and when the stage changes, and only into an empty
    /// field (`CrewFocus.target`): a field that takes the focus from code selects all its text, and the next
    /// key would replace the draft. So after a resize the text stays and the caret does not.
    @FocusState private var focus: CrewFocus?

    init(state: AppState, console: CrewConsole, planOpenAtStart: Bool = false) {
        self.state = state
        self.console = console
        self.planOpenAtStart = planOpenAtStart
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
            if !isSnapshot {
                console.start()
                focus = console.focusTarget()
            }
        }
        // A plan that appears has its note focused, and a run that ends has the task box focused. The trigger is
        // the stage alone, so a key press does not redraw this view. The text is read when the stage changes.
        .onChange(of: stageFocus) { _, _ in
            if !isSnapshot, let target = console.focusTarget() { focus = target }
        }
        .onDisappear { if !isSnapshot { console.stop() } }
        .onChange(of: state.crewHandOffAllowed) { _, allowed in console.handOffAllowed = allowed }
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xl) {
            composer
            CrewStageView(
                console: console, team: crew.team, running: runs.running, since: runs.runningSince,
                question: question, field: $focus,
                planOpenAtStart: planOpenAtStart,
                runAgain: { console.drafts.draft = $0; focus = .task })
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var composer: some View {
        CrewComposer(
            console: console, leadName: leadName, draft: Bindable(console.drafts).draft, focus: $focus,
            lockedBy: lockedBy, primary: sendIsPrimary, send: { console.sendDraft() })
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

    /// Why Send does nothing now.
    private var lockedBy: String? {
        if console.isStopped { return console.stoppedText }
        switch console.stage {
        case .running: return "\(leadName ?? "The Crew") is working. Send after it ends."
        case .external: return "A run from a terminal works in this project. Send after it ends."
        case .deciding: return "Answer the plan first. Your draft waits here."
        default:
            if console.project == nil { return "Choose a project first." }
            return console.pin == .unset ? CrewConsole.unpinnedText : nil
        }
    }

    private var stageFocus: CrewFocus? { CrewFocus.target(stage: console.stage, stopped: console.isStopped) }

    /// One primary button for the page: Resume while stopped, Approve while a plan waits, else Send.
    private var sendIsPrimary: Bool { !console.isStopped && !isDeciding }

    /// The question of a run that this app started, while its plan file is not read yet.
    private var question: String? {
        if case .choice(let choice)? = runs.card { return choice.primary?.text }
        return nil
    }
}
