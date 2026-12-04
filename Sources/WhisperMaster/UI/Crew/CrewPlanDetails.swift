import SwiftUI

/// The whole plan, one click away: a toggle and, open, the steps, the files and the tests. The Stage draws it
/// under Approve and Not now, so an open plan never pushes the decision down. The toggle is hand drawn, not a
/// `DisclosureGroup`, because that is an AppKit control and the snapshot renderer cannot draw it. The Stage
/// holds `open`.
struct CrewPlanDetails: View {
    let plan: CrewPlan
    @Binding var open: Bool
    @Environment(\.isSnapshot) private var isSnapshot

    /// At most 220 pt tall, then it scrolls.
    static let detailsHeight: CGFloat = 220
    /// The indent that lines the details up under the values of the summary rows.
    private static let indent = CrewPlanSummary.labelWidth + 12

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            toggle
            if open { details }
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
        .padding(.leading, Self.indent - Theme.Space.sm)
        .accessibilityValue(open ? "Expanded" : "Collapsed")
    }

    @ViewBuilder private var details: some View {
        let lists = VStack(alignment: .leading, spacing: 14) {
            if !plan.steps.isEmpty {
                list("Steps", plan.steps.enumerated().map { ("\($0.offset + 1)", $0.element) })
            }
            if !plan.files.isEmpty { list("Files", plan.files.map { ("\u{2022}", $0) }, mono: true) }
            if !plan.tests.isEmpty { list("Tests", plan.tests.map { ("\u{2022}", $0) }) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // `fixedSize`: the list is its own height up to the cap. A ScrollView takes the room that a taller column
        // offers, and the Stage grows when the task list beside it does.
        if isSnapshot {
            // `ImageRenderer` cannot draw a `ScrollView`.
            lists.frame(maxHeight: Self.detailsHeight, alignment: .top).fixedSize(horizontal: false, vertical: true)
                .clipped().padding(.leading, Self.indent)
        } else {
            ScrollView { lists }.frame(maxHeight: Self.detailsHeight).fixedSize(horizontal: false, vertical: true)
                .padding(.leading, Self.indent)
        }
    }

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
