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
/// The shape is `NotchButton`, the one button set on the notch.
struct NotchConsentChoice: View {
    enum Answer { case once, always, no }
    typealias Fill = NotchButton.Fill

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
        NotchButton(title, fill: Self.fill(answer, warned: warned), danger: answer == .no,
                    accessibilityLabel: accessibilityLabel, action: action)
    }
}
