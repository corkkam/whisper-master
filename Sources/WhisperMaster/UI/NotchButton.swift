import SwiftUI

/// The one button on the notch, in every band and in the hover panel.
///
/// It replaces the pills each banner used to draw by hand: the quiet capsule on the
/// Bluetooth and meeting prompts, the bone capsule on Copy and on a draft, the three
/// consent answers, the Join pill, the 20pt close glyph and the 15pt `stop.circle.fill`.
/// They disagreed on padding (9, 10 and `Theme.Space.md`), on height (about 20 to 28pt)
/// and on type, so two buttons side by side never lined up.
///
/// **Four fills, no ember.** Ember means a live capture, so it is never a button fill
/// on the bezel (`UI/CLAUDE.md`).
///   - `.bone`: the one action a band exists for. Dark ink on bone.
///   - `.soft`: a supporting action. Bone ink on a 12% bone fill.
///   - `.none`: no fill. A text or icon action that stays out of the way.
///   - `.ring`: a hairline ring, for a control on the live bar (the x). It draws at `height` and
///     takes clicks in a `hitTarget` square, because the bar is only as tall as the menu bar.
/// `danger` swaps the ink to `Theme.Notch.danger` and never the fill.
///
/// The geometry is pinned (`height`, `horizontalPadding`, `spacing`), not measured: the
/// band's height is decided before the card lays out. An icon-only button is a `height`
/// square, so a close glyph and a stop glyph both have a 24pt target.
///
/// Reduce Transparency: the soft fill is a flat 12% tint on the flat black surface. It
/// is not a material and nothing behind it shows through, so it needs no opaque variant.
struct NotchButton: View {
    enum Fill: Equatable { case bone, soft, none, ring }
    enum Ink: Equatable { case surface, text, secondary, danger }

    /// Visible text, or nil for an icon-only button.
    let title: String?
    /// A leading symbol beside the title, or the only content when `title` is nil.
    var symbol: String?
    /// What VoiceOver says. A tooltip is not an accessibility label.
    let label: String
    var fill: Fill = .soft
    var danger = false
    let action: () -> Void

    /// Height of every button, and the side of an icon-only one.
    static let height: CGFloat = 24
    /// Space either side of a title.
    static let horizontalPadding: CGFloat = 10
    /// Gap between two buttons in one row.
    static let spacing: CGFloat = 6
    /// Gap between a symbol and its title.
    static let symbolGap: CGFloat = 5
    /// Glyph size in an icon-only button and beside a title.
    static let iconOnlyGlyph: CGFloat = 11
    static let titledGlyph: CGFloat = 10
    /// The click target of a `.ring` button. The ring itself draws at `height`.
    static let hitTarget: CGFloat = 28

    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, symbol: String? = nil, fill: Fill = .soft, danger: Bool = false,
         accessibilityLabel: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.label = accessibilityLabel ?? title
        self.fill = fill
        self.danger = danger
        self.action = action
    }

    /// An icon-only button. `label` is required because there is no text to fall back to.
    init(symbol: String, label: String, fill: Fill = .none, danger: Bool = false,
         action: @escaping () -> Void) {
        self.title = nil
        self.symbol = symbol
        self.label = label
        self.fill = fill
        self.danger = danger
        self.action = action
    }

    /// The ink on a fill. Dark on bone, whatever `danger` says: danger ink on bone does
    /// not read. An icon with no fill is one step quieter than a titled one.
    static func ink(fill: Fill, danger: Bool, iconOnly: Bool) -> Ink {
        if fill == .bone { return .surface }
        if danger { return .danger }
        return fill == .none && iconOnly ? .secondary : .text
    }

    private var ink: Color {
        switch Self.ink(fill: fill, danger: danger, iconOnly: title == nil) {
        case .surface: Theme.Notch.surface
        case .text: Theme.Notch.text
        case .secondary: Theme.Notch.textSecondary
        case .danger: Theme.Notch.danger
        }
    }

    private var fillColor: Color {
        switch fill {
        case .bone: Theme.Notch.text
        case .soft: Theme.Notch.text.opacity(0.12)
        case .none, .ring: .clear
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: Self.symbolGap) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: title == nil ? Self.iconOnlyGlyph : Self.titledGlyph,
                                      weight: .semibold))
                }
                if let title {
                    Text(title).font(Typography.notchButton).lineLimit(1)
                }
            }
            .foregroundStyle(ink)
            .padding(.horizontal, title == nil ? 0 : Self.horizontalPadding)
            .frame(minWidth: Self.height, minHeight: Self.height, maxHeight: Self.height)
            .fixedSize()
            .background(Capsule().fill(fillColor))
            .overlay(Capsule().strokeBorder(fill == .ring ? Theme.Notch.textSecondary : .clear, lineWidth: 1))
            .padding(fill == .ring ? (Self.hitTarget - Self.height) / 2 : 0)
            // A clear fill is not hit-tested, so the padding would not be a target.
            .contentShape(fill == .ring ? AnyShape(Rectangle()) : AnyShape(Capsule()))
            .opacity(isEnabled ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .pointerCursor()
    }
}
