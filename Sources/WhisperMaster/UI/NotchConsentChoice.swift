import SwiftUI

/// One answer on a consent card. The connector card (`NotchApprovalBanner`) and the
/// coding agent's (`NotchAgentAskBanner`) draw the same three, so a permission from
/// Claude Code stays the same object as a write to a connector.
///
/// **Once is the strongest button, and Always is not.** Always makes a standing grant, so
/// it must never be the one that draws the eye: it has the quiet fill, and Once has the
/// bone one. A card that carries a read warning (`PendingApproval.readWarning`) fills
/// none of them. The model built that write from text it read, and a filled Once is
/// the habitual tap the warning asks the person not to make. No keeps its danger text.
/// The capsule geometry is hand-tuned and unchanged, as for every banner pill
/// (`UI/CLAUDE.md`).
struct NotchConsentChoice: View {
    enum Answer { case once, always, no }
    enum Fill: Equatable { case bone, soft, none }

    let title: String
    let answer: Answer
    /// The card shows a read warning.
    let warned: Bool
    let accessibilityLabel: String
    let action: () -> Void

    /// The one rule of emphasis, pure so a test can pin it.
    static func fill(_ answer: Answer, warned: Bool) -> Fill {
        if warned { return .none }
        return answer == .once ? .bone : .soft
    }

    var body: some View {
        let fill = Self.fill(answer, warned: warned)
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(Typography.notchCaption)
            // Dark ink on the bone fill: bone text on it would vanish.
            .foregroundStyle(fill == .bone ? Theme.Notch.surface
                : answer == .no ? Theme.Notch.danger : Theme.Notch.text)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            // A clear fill is not hit-tested, and the warned card has no fill.
            .contentShape(Capsule())
            .background(Capsule().fill(Self.color(fill)))
            .accessibilityLabel(accessibilityLabel)
            .pointerCursor()
    }

    private static func color(_ fill: Fill) -> Color {
        switch fill {
        case .bone: return Theme.Notch.text
        case .soft: return Theme.Notch.text.opacity(0.12)
        case .none: return .clear
        }
    }
}
