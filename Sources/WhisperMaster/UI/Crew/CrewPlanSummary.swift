import SwiftUI

/// What a plan says, in the Stage: the goal, its scope, its gates and advisers and the question,
/// with the whole plan one click away. A plan that is not on disk shows what it has. The toggle
/// is hand drawn, not a `DisclosureGroup`, because that is an AppKit control and the snapshot
/// renderer cannot draw it.
struct CrewPlanSummary: View {
    let plan: CrewPlan?
    /// The task's own text, for a plan that is not read yet.
    let title: String
    /// What the question asks when the plan file has none.
    var question: String?
    @State private var open: Bool
    @Environment(\.isSnapshot) private var isSnapshot

    init(plan: CrewPlan?, title: String, question: String? = nil, startsOpen: Bool = false) {
        self.plan = plan
        self.title = title
        self.question = question
        _open = State(initialValue: startsOpen)
    }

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
            row("Goal") { Text(goal).foregroundStyle(CrewInk.text).lineLimit(open ? nil : 3) }
            if let scope { row("Scope") { Text(scope).foregroundStyle(CrewInk.secondary) } }
            if let plan, !plan.gates.isEmpty || !plan.advisers.isEmpty { crowd(plan) }
            // The question stays above the plan, so the decision is never pushed down by it.
            if let ask { row("Question") { Text(ask).foregroundStyle(CrewInk.text) } }
            if plan != nil { toggle }
            if open, let plan { details(plan) }
        }
    }

    // MARK: Rows

    private func row<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).monoLabel().foregroundStyle(CrewInk.tertiary).frame(width: 84, alignment: .leading)
            value().font(Typography.body).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func crowd(_ plan: CrewPlan) -> some View {
        row("Gates") {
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

    private var toggle: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .bold))
                Text(open ? "Hide the full plan" : "Read the full plan")
            }
        }
        .textButton()
        .padding(.leading, 84 + 12 - Theme.Space.sm)
        .accessibilityValue(open ? "Expanded" : "Collapsed")
    }

    // MARK: The whole plan

    /// At most 220 pt tall, then it scrolls, so Approve moves down by that much and no more.
    @ViewBuilder private func details(_ plan: CrewPlan) -> some View {
        let lists = VStack(alignment: .leading, spacing: 14) {
            if !plan.steps.isEmpty {
                list("Steps", plan.steps.enumerated().map { ("\($0.offset + 1)", $0.element) })
            }
            if !plan.files.isEmpty { list("Files", plan.files.map { ("\u{2022}", $0) }, mono: true) }
            if !plan.tests.isEmpty { list("Tests", plan.tests.map { ("\u{2022}", $0) }) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        if isSnapshot {
            // `ImageRenderer` cannot draw a `ScrollView`.
            lists.frame(maxHeight: Self.detailsHeight, alignment: .top).clipped().padding(.leading, 96)
        } else {
            ScrollView { lists }.frame(maxHeight: Self.detailsHeight).padding(.leading, 96)
        }
    }

    static let detailsHeight: CGFloat = 220

    private func list(_ label: String, _ lines: [(String, String)], mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).monoLabel().foregroundStyle(CrewInk.tertiary)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(line.0).font(Typography.monoSmall).foregroundStyle(CrewInk.tertiary)
                        .frame(width: 18, alignment: .trailing)
                    Text(line.1)
                        .font(mono ? Typography.monoSmall : Typography.subheadline)
                        .foregroundStyle(CrewInk.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
