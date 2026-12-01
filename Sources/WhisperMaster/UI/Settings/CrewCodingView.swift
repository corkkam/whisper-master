import SwiftUI

/// The Coding tab when Shed is not running (dev builds): the Crew's home. Set it up,
/// give it a task, answer the question it stopped on, read its last answer, and see
/// the team. Everything goes through `CrewRuns` and `CrewAgents`, the same paths the
/// chord, the notch card and the rail use, so the window adds no second way to run.
struct CrewCodingView: View {
    @Bindable var state: AppState
    var openAgentSettings: () -> Void
    @Environment(\.isSnapshot) private var isSnapshot
    @State private var draft = ""
    @State private var refusal: String?

    private var crew: CrewAgents { state.agents.crew }
    private var runs: CrewRuns { state.agents.crewRuns }
    private var ready: Bool {
        state.crewFacesEnabled && crew.project != nil && state.crewHandOffAllowed
    }
    private var leadName: String {
        crew.team.first { $0.identity.role == .lead }?.identity.name ?? "the Crew"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if !ready { setup }
            if ready || runs.pending != nil { taskCard }
            if let last = runs.lastResult, runs.running == nil { lastAnswer(last) }
            if !crew.team.isEmpty { teamCard }
            shedCard
        }
    }

    // MARK: Set up

    private var setup: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Set up the Crew")
            SettingsCard {
                SettingsRow(
                    "Show Crew faces",
                    tag: "Dev",
                    subtitle: "Reads what your Crew is doing and shows its faces at the right "
                        + "edge of the screen."
                ) {
                    ThemeToggle(isOn: $state.crewFacesEnabled, label: "Show Crew faces")
                }
                RowDivider()
                CrewHandOffRow(state: state)
            }
        }
    }

    // MARK: Task, question, progress

    private var taskCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(runs.pending != nil ? "\(leadName) asks" : "Give \(leadName) a task")
            SettingsCard {
                if crew.stopped { stoppedRow; RowDivider() }
                if let running = runs.running { runningRow(running); RowDivider() }
                if runs.pending != nil, case .choice(let choice)? = runs.card,
                   let question = choice.primary {
                    questionRow(choice, question)
                    RowDivider()
                }
                taskField
            }
        }
    }

    private var stoppedRow: some View {
        SettingsRow("Every Crew run is stopped", subtitle: "Stop all Crew runs is on. Resume to run tasks again.") {
            Button("Resume") { crew.resumeAll() }
                .secondaryButton()
                .disabled(isSnapshot)
        }
    }

    private func runningRow(_ run: CrewRuns.Run) -> some View {
        SettingsRow("\(leadName) is working", subtitle: run.task) {
            HStack(spacing: Theme.Space.sm) {
                if let since = runs.runningSince {
                    Text(since, style: .relative)
                        .font(Typography.caption)
                        .foregroundStyle(Theme.textTertiary)
                        .monospacedDigit()
                }
                Button("Stop") { crew.stopAll() }
                    .secondaryButton()
                    .disabled(isSnapshot)
            }
        }
    }

    private func questionRow(_ choice: AgentChoice, _ question: AgentChoice.Question) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text(question.text)
                .font(Typography.body)
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Theme.Space.sm) {
                Button(CrewRuns.approve) { runs.answer(choice, selected: [CrewRuns.approve]) }
                    .primaryButton()
                    .disabled(runs.running != nil)
                Button(CrewRuns.notNow) { runs.answer(choice, selected: [CrewRuns.notNow]) }
                    .textButton()
            }
            Text("Or write your answer below. \(leadName) continues the task with it.")
                .font(Typography.caption)
                .foregroundStyle(Theme.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Theme.Space.sm)
    }

    private var taskField: some View {
        let answering = runs.pending != nil
        let placeholder = answering ? "Your answer" : "What should the Crew do? You can also hold fn + control and say it."
        return VStack(alignment: .trailing, spacing: Theme.Space.sm) {
            Group {
                if isSnapshot {
                    Text(placeholder)
                        .foregroundStyle(Theme.textTertiary)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
                } else {
                    TextField(placeholder, text: $draft, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(2...6)
                }
            }
            .font(Typography.body)
            .padding(Theme.Space.sm)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.textPrimary.opacity(0.04)))
            HStack(spacing: Theme.Space.sm) {
                if let refusal {
                    Text(refusal).font(Typography.caption).foregroundStyle(Theme.danger)
                }
                Spacer(minLength: 0)
                Button(answering ? "Send answer" : "Send to \(leadName)", action: send)
                    .modifier(SendStyle(primary: !answering))
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || runs.running != nil || crew.project == nil)
            }
        }
        .padding(.vertical, Theme.Space.sm)
    }

    /// One primary button per view: Approve holds it while a question waits.
    private struct SendStyle: ViewModifier {
        let primary: Bool
        func body(content: Content) -> some View {
            if primary { content.primaryButton() } else { content.secondaryButton() }
        }
    }

    private func send() {
        guard let project = runs.pending?.project ?? crew.project else { return }
        refusal = runs.start(draft, project: project)
        if refusal == nil { draft = "" }
    }

    // MARK: Result, team, Shed

    private func lastAnswer(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Last answer")
            SettingsCard {
                Text(text)
                    .font(Typography.body)
                    .foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, Theme.Space.sm)
            }
        }
    }

    private var teamCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Team · \(crew.project.map(AgentSession.repoName(fromPath:)) ?? "")")
            SettingsCard {
                ForEach(Array(crew.team.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { RowDivider() }
                    HStack(spacing: Theme.Space.md) {
                        // Still faces: a list of moving faces in a window is noise.
                        AgentFaceView(identity: item.identity, state: item.state, size: 30,
                                      reducedMotion: true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.identity.name)
                                .font(Typography.bodyMedium)
                                .foregroundStyle(Theme.textPrimary)
                            Text(item.identity.roleWords.prefix(1).uppercased()
                                 + item.identity.roleWords.dropFirst() + " · " + item.accessibilityValue)
                                .font(Typography.caption)
                                .foregroundStyle(Theme.textTertiary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 6)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private var shedCard: some View {
        SettingsCard {
            SettingsRow(
                "Shed",
                subtitle: "Shed is not running on this Mac. When it runs, its own page shows in this tab."
            ) {
                Button("Coding agents settings", action: openAgentSettings)
                    .textButton()
            }
        }
    }
}
