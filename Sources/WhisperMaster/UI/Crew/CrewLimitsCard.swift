import SwiftUI

/// The right column's second card: how far the Crew goes alone and what one task may cost. Both
/// are written to `crew.json` through the kit, from a click only, and read back; a run in flight
/// or a global stop locks them, and the card says why. L4 and L5 stay in the terminal.
struct CrewLimitsCard: View {
    let console: CrewConsole

    static let levels: [(level: CrewAutonomy, words: String)] = [
        (.l1, "Plans and reads. Never edits."),
        (.l2, "Runs, then asks before it edits."),
        (.l3, "Edits on its own, inside the guard."),
    ]
    /// One click moves the cap by this much.
    static let capStep = 0.5

    private var locked: Bool { console.lockReason != nil || console.project == nil }
    /// The Stage has this button, in its header, while a run from a terminal works.
    private var stageHoldsStop: Bool {
        if case .external = console.stage { return !console.isStopped }
        return false
    }
    private var set: CrewAutonomy? { console.budget?.configuredLevel.flatMap { CrewAutonomy(rawValue: $0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Limits")
            SettingsCard(boxed: true, contentPadding: 18) {
                VStack(alignment: .leading, spacing: 16) {
                    autonomy
                    if let cap = console.taskCap, let value = cap.value { capRow(cap, value) }
                    if let reason = console.limitsError ?? console.lockReason {
                        Text(reason)
                            .font(Typography.caption)
                            .foregroundStyle(console.limitsError != nil ? Theme.danger : Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // Tell me is not a limit and no run locks it, so the lock reason above must not read as its own.
                    RowDivider()
                    tellMe
                    if !stageHoldsStop {
                        Button("Stop all runs") { console.stopAll() }
                            .destructiveButton()
                            .disabled(console.isStopped)
                    }
                }
            }
        }
    }

    // MARK: Autonomy

    private var autonomy: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Autonomy").monoLabel().foregroundStyle(Theme.textTertiary)
            CrewChoicePills(
                options: CrewAutonomy.allCases, selected: set, title: \.rawValue,
                enabled: { _ in !locked }, label: "Autonomy level", choose: { console.setAutonomy($0) })
            Text(note)
                .font(Typography.subheadline)
                .foregroundStyle(console.levelNote == nil ? Theme.textSecondary : Theme.warning)
                .fixedSize(horizontal: false, vertical: true)
            Text("L4 and L5 stay in the terminal.")
                .font(Typography.caption)
                .foregroundStyle(Theme.textTertiary)
        }
    }

    /// What the level means, or why it is not what was set.
    private var note: String {
        if let demoted = console.levelNote { return demoted }
        if let set { return Self.levels.first { $0.level == set }?.words ?? "" }
        if let level = console.budget?.configuredLevel { return "\(level) is set in the terminal." }
        return "The level is not read yet."
    }

    // MARK: Tell me

    /// How a task that you type tells you it is done. It is not a limit, so no run locks it: a person
    /// may set Quiet while a run works.
    private var tellMe: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tell me").monoLabel().foregroundStyle(Theme.textTertiary)
            CrewChoicePills(
                options: CrewTellMe.allCases, selected: console.tellMe, title: \.title,
                label: "Tell me when a task you typed ends", choose: { console.setTellMe($0) })
            Text("Applies to tasks you type. A task you speak answers aloud.")
                .font(Typography.caption)
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Cap

    /// The cap is the total for a task: every run of it adds up to this. The kit stops one run lower, to keep a
    /// reserve, and the composer says so ("this run stops at"). The row and the composer name two numbers.
    static let capCaption = "All runs of one task add up to this. A run stops lower to keep a reserve."

    private func capRow(_ cap: CrewBudget.Cap, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: Theme.Space.sm) {
                Text("Task total").monoLabel().foregroundStyle(Theme.textTertiary)
                Spacer(minLength: 0)
                Button { console.setTaskCap(value - Self.capStep) } label: {
                    Image(systemName: "minus").font(.system(size: 12, weight: .semibold))
                }
                .iconButton(size: 28, tooltip: "Lower the cap")
                .disabled(locked || value - Self.capStep < (cap.min ?? 0) - 0.001)
                .accessibilityLabel("Lower the cap")
                Text(CrewInk.money(value))
                    .font(Typography.mono)
                    .monospacedDigit()
                    .foregroundStyle(Theme.textPrimary)
                    .frame(minWidth: 58)
                Button { console.setTaskCap(value + Self.capStep) } label: {
                    Image(systemName: "plus").font(.system(size: 12, weight: .semibold))
                }
                .iconButton(size: 28, tooltip: "Raise the cap")
                .disabled(locked || value + Self.capStep > (cap.max ?? .infinity) + 0.001)
                .accessibilityLabel("Raise the cap")
            }
            Text(Self.capCaption)
                .font(Typography.caption)
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
