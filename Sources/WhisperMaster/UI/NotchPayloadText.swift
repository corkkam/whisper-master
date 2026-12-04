import SwiftUI

/// The whole of what a consent card asks the person to approve: a message, a note, a
/// shell command, a link. It shows up to `lines` lines and then scrolls, so nothing is
/// cut and no length is refused. The connector card (`NotchApprovalBanner`) and the
/// coding agent's (`NotchAgentAskBanner`) both draw it, so the two cannot disagree on
/// how a long payload looks.
///
/// Drawn in `Theme.Notch.text`, not the dim caption colour of the line above it: it is
/// the line that decides, and the dim one read as fine print. The font is the row's own
/// caption face on purpose, because `ApprovalCopy.estimatedLines` was measured on it.
///
/// A one-line payload that fits shows as plain text, so a short message stays centred.
/// Anything longer, or with a line break, goes in the scroll area. The estimate sets only
/// the area's height. The foot fade is measured: it shows while text is below the area
/// and goes away at the end, so a wrong estimate scrolls rather than clips, and a text
/// that fits does not fade. `ImageRenderer` draws one pass and cannot scroll or measure,
/// so a snapshot shows the visible lines, clipped, and fades by the estimate.
struct NotchPayloadText: View {
    let text: String
    /// Lines the area shows before it scrolls. The band's height is decided before the
    /// card lays out (`NotchApprovalBanner.thickness`, `NotchAgentPanel.thickness`), so
    /// the caller passes the number it charged for.
    let lines: Int
    /// Which card this is. A new card starts at the top of its text.
    let identity: String

    @Environment(\.isSnapshot) private var isSnapshot
    /// Text is below the scroll area's foot, as measured. Live card only.
    @State private var moreBelow = false

    /// Height of one caption line plus the 1pt stack gap, rounded up (10.5pt text,
    /// about 12.5pt tall). Pinned, not measured, for the same reason as the lines.
    static let lineHeight: CGFloat = 14

    var body: some View {
        Group {
            if text.contains(where: \.isNewline) {
                scrollArea
            } else {
                ViewThatFits(in: .horizontal) {
                    Text(text).fixedSize()
                    scrollArea
                }
            }
        }
        // The caption face, set here and not inherited: the banner's sub-line is 12pt
        // regular, and the line estimate was measured on 10.5pt semibold.
        .font(Typography.notchCaption)
        .foregroundStyle(Theme.Notch.text)
    }

    @ViewBuilder
    private var scrollArea: some View {
        let height = CGFloat(lines) * Self.lineHeight
        let content = Text(text)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        if isSnapshot {
            content.frame(height: height, alignment: .top).clipped()
                .mask(Self.foot(fades: Self.overflows(text, lines: lines)))
        } else {
            ScrollView(.vertical, showsIndicators: true) {
                content.background(GeometryReader { proxy in
                    Color.clear.preference(key: DetailBottomKey.self,
                                           value: proxy.frame(in: .named(Self.scrollSpace)).maxY)
                })
            }
            .coordinateSpace(.named(Self.scrollSpace))
            .frame(height: height)
            .onPreferenceChange(DetailBottomKey.self) { bottom in
                let more = Self.hasMoreBelow(contentBottom: bottom, visibleHeight: height)
                if more != moreBelow { moreBelow = more }
            }
            .mask(Self.foot(fades: moreBelow))
            .id(identity)
        }
    }

    /// The scroll area's own coordinate space, where the text's bottom edge is read.
    private static let scrollSpace = "NotchPayloadText.detail"

    /// More text than `lines` hold, by the estimate. The snapshot's fade only.
    static func overflows(_ text: String, lines: Int) -> Bool {
        ApprovalCopy.estimatedLines(text) > lines
    }

    /// Whether text is still below the visible area. Half a point of slack, so a
    /// rounding error at the end of the text does not keep the fade on.
    static func hasMoreBelow(contentBottom: CGFloat, visibleHeight: CGFloat) -> Bool {
        contentBottom > visibleHeight + 0.5
    }

    /// The mask on the scroll area: the last part of it fades only while more is below.
    static func foot(fades: Bool) -> LinearGradient {
        LinearGradient(
            stops: [.init(color: .black, location: 0),
                    .init(color: .black, location: fades ? 0.7 : 1),
                    .init(color: .black.opacity(fades ? 0.25 : 1), location: 1)],
            startPoint: .top, endPoint: .bottom)
    }
}

/// The bottom edge of a scrolling payload, in the scroll area's coordinate space.
private struct DetailBottomKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
