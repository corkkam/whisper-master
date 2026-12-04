import SwiftUI

/// The page before the Crew can run: four steps, in the order that each needs the one before.
/// The first missing step carries the primary button. The kit has no button, because the app does
/// not install it: that writes into the person's repo and is their call.
struct CrewSetupStage: View {
    let console: CrewConsole
    let state: AppState
    @State private var refusal: String?

    var body: some View {
        let steps = console.setup
        let current = steps.firstIndex { !$0.done }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionLabel("Set up the Crew")
                Spacer(minLength: 0)
                Text("\(steps.filter(\.done).count) of \(steps.count)")
                    .monoLabel()
                    .foregroundStyle(Theme.textTertiary)
            }
            progress(steps, current: current)
            SettingsCard {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    if index > 0 { RowDivider() }
                    row(step, isCurrent: index == current)
                }
            }
            if let refusal {
                Text(refusal).font(Typography.caption).foregroundStyle(Theme.danger)
            }
        }
    }

    private func row(_ step: CrewSetupStep, isCurrent: Bool) -> some View {
        HStack(spacing: 14) {
            StepMark(done: step.done, current: isCurrent)
            switch step.kind {
            case .claude:
                SettingsRow("Claude Code", subtitle: step.done
                    ? "Found on this Mac."
                    : "Not found. Install Claude Code, then open this page again.") { EmptyView() }
            case .kit:
                SettingsRow("Crew kit", subtitle: kitLine(step)) { EmptyView() }
            case .project:
                SettingsRow("Project folder", subtitle: step.done
                    ? (step.detail ?? "") + " has a Crew."
                    : "Choose a folder that has a .crew/crew.json.") { projectButton(step, isCurrent: isCurrent) }
            case .handOff:
                // The consent names the project the Crew works in, so it waits for the folder.
                CrewHandOffRow(state: state).disabled(!console.setup.contains { $0.kind == .project && $0.done })
            }
        }
    }

    /// A kit that is there but below `CrewRuns.minKit` has a path and is not done: the app refuses to start on it.
    private func kitLine(_ step: CrewSetupStep) -> String {
        if step.done { return "Found at \(step.detail ?? "~/.crew/bin/crew")." }
        guard step.detail != nil else { return "Not found. In the app repo, run python3 crew-kit/bin/crew install." }
        let found = console.probe.kitVersion.map { "Crew kit \($0) is" } ?? "The Crew kit is"
        return "\(found) older than this app needs (\(CrewRuns.minKit)). "
            + "From the branch of this build, run python3 crew-kit/bin/crew install."
    }

    /// One segment for each step: done in signal, the step to do now in ember, the rest faint.
    private func progress(_ steps: [CrewSetupStep], current: Int?) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                Capsule(style: .continuous)
                    .fill(step.done ? Theme.Signal.base : (index == current ? Theme.Ember.base : Theme.lineSoft))
                    .frame(height: 3)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private func projectButton(_ step: CrewSetupStep, isCurrent: Bool) -> some View {
        let button = Button(step.done ? "Change\u{2026}" : "Choose a folder\u{2026}") {
            refusal = CrewFolderPicker.choose(for: console)
        }
        if step.done {
            button.textButton()
        } else if isCurrent {
            button.primaryButton().keyboardShortcut(.return, modifiers: .command)
        } else {
            button.secondaryButton()
        }
    }
}

/// The mark in front of a step: a check when it is done, an ember ring on the step to do now and
/// a faint ring on the steps after it. A shape and a colour, so it never reads by colour alone.
private struct StepMark: View {
    let done: Bool
    let current: Bool

    var body: some View {
        ZStack {
            if done {
                Circle().fill(Theme.accent2)
                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
            } else {
                Circle().strokeBorder(current ? Theme.accent : Theme.textTertiary, lineWidth: 1.6)
            }
        }
        .frame(width: 20, height: 20)
        .accessibilityLabel(done ? "Done" : (current ? "To do now" : "To do later"))
    }
}
