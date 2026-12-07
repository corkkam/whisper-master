import SwiftUI

/// What a plan says, in the Stage: the goal, its scope, its gates and advisers and the question. The whole
/// plan is `CrewPlanDetails`, which the Stage draws under the buttons, so the plan never pushes Approve down.
/// A plan that is not on disk shows what it has.
struct CrewPlanSummary: View {
    let plan: CrewPlan?
    /// The task's own text, for a plan that is not read yet.
    let title: String
    /// What the question asks when the plan file has none.
    var question: String?
    /// The whole plan is open, so the goal shows in full too.
    var expanded = false

    /// The width of a row's label, which the note row and the details toggle line up with.
    static let labelWidth: CGFloat = 84

    private var goal: String { plan?.goal ?? plan?.title ?? title }

    /// "3 files · 5 steps · tests: swift test".
    private var scope: String? {
        guard let plan else { return nil }
        var parts: [String] = []
        if !plan.files.isEmpty { parts.append(plan.files.count == 1 ? "1 file" : "\(plan.files.count) files") }
        if !plan.steps.isEmpty { parts.append(plan.steps.count == 1 ? "1 step" : "\(plan.steps.count) steps") }
        if let test = plan.tests.first { parts.append("tests: " + test) }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{B7} ")
    }

    /// The question the owner is asked. A plan with no open question gets the Goal under
    /// "Approve this plan?", which the Goal row already shows.
    private var ask: String? {
        let text = plan?.question ?? question
        guard let text, !text.hasPrefix("Approve this plan?") else { return nil }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Self.row("Goal") { Text(goal).foregroundStyle(CrewInk.text).lineLimit(expanded ? nil : 3) }
            if let scope { Self.row("Scope") { Text(scope).foregroundStyle(CrewInk.secondary) } }
            if let plan, !plan.gates.isEmpty || !plan.advisers.isEmpty { crowd(plan) }
            if let ask { Self.row("Question") { Text(ask).foregroundStyle(CrewInk.text) } }
        }
    }

    /// A label in mono and its value. The Stage's note row uses it too.
    static func row<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).monoLabel().foregroundStyle(CrewInk.tertiary).frame(width: labelWidth, alignment: .leading)
            value().font(Typography.body).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func crowd(_ plan: CrewPlan) -> some View {
        Self.row("Gates") {
            HStack(spacing: 6) {
                if plan.gates.isEmpty { Text("none").foregroundStyle(CrewInk.tertiary) }
                ForEach(plan.gates, id: \.self) { OnInkChip($0, tint: CrewInk.warning) }
                if !plan.advisers.isEmpty {
                    Text("Advisers").monoLabel().foregroundStyle(CrewInk.tertiary).padding(.leading, 8)
                    Text(plan.advisers.joined(separator: ", ")).foregroundStyle(CrewInk.secondary)
                }
            }
        }
    }
}
