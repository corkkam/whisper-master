import SwiftUI

/// The light inside the notch band — the band's whole visual state language.
///
/// A matte black surface can only say one thing. Lighting its edges in the state's
/// own hue lets the band say what it is doing before you've read a word of it:
/// ember while it's listening to you, signal while the machine works, danger when
/// it failed. This is the notch equivalent of the accent-tinted glow the app uses
/// for elevation everywhere else (§4 — *"active state = accent-tinted shadow, not
/// a bright border"*), which is why it is a glow and not a coloured stroke.
///
/// **One light source, two layers.** The first attempt lit the trailing corner,
/// the bottom lip and *both* bottom corners independently; on a pure black band
/// that stacked into brown smudges with visible seams, and the leading-corner
/// bloom sat right under the words. So the light now comes from a single place —
/// the trailing corner, behind the orb, which is the one element that is actually
/// lit — and everything else is that source falling off:
///
///   1. **The bloom** — an elliptical falloff anchored to the trailing edge.
///      Previously hard-coded ember inside `NotchTranscriptRow`; it moved here so
///      every state gets it and only one place decides the hue.
///   2. **The bottom lip** — a shallow wash along the bottom edge, masked so it
///      fades to nothing before it reaches the leading edge. That keeps the light
///      physically coherent (it belongs to the bloom) and keeps it off the words,
///      which start at the leading edge and must stay the most readable thing on
///      the band.
///
/// Ember over black goes brown fast, so the strengths in `NotchActivity` are low
/// on purpose. If a state needs to feel more urgent, that is the glyph's job or
/// the copy's — not more light.
///
/// **Nothing here loops.** §6 is explicit that nothing in this system bounces,
/// overshoots, or animates perpetually, and the one breathing element in the app
/// is the record dot, where the breath means "you are live". A pulsing notch would
/// spend that meaning twice. State changes crossfade on the house curve; that is
/// the only motion.
/// **Two looks, one constant.** `Style.haze` is what ships: the 300pt trailing bloom and the
/// bottom-lip wash. `Style.hairline` is the quieter look the 2026-12-04 notch round asked
/// for: a 1pt line on the lip that fades over 120pt, and a bloom under the orb of 0.12 or
/// less. It stays off until a screenshot on a real bezel shows it reads as light and not as
/// a smudge or a stroke (`shipped`). Both are built and tested, so the switch is one line.
struct NotchGlow: View {
    enum Style: Equatable {
        case haze
        case hairline
    }

    /// The look the band ships with. **`.haze`** until the real-bezel screenshots of
    /// `.hairline` are judged. The caretaker changes this one line, with the verdict in the
    /// session record.
    static let shipped: Style = .haze

    /// What the band is doing. `.idle` renders nothing at all.
    let activity: NotchActivity
    /// Which look to draw. Tests and renders force one; the band uses `shipped`.
    var style: Style = NotchGlow.shipped

    /// How far in from the trailing edge the bloom reaches. Stops well short of
    /// the words.
    static let bloomWidth: CGFloat = 300
    /// Height of the wash rising off the bottom lip.
    private static let edgeHeight: CGFloat = 22

    /// `.hairline`: thickness of the lip line.
    static let hairlineHeight: CGFloat = 1
    /// `.hairline`: how far the line takes to fade to nothing, in from the light's side.
    static let hairlineFade: CGFloat = 120
    /// `.hairline`: the line is a thin edge, so it needs more alpha than a bloom to read.
    /// Capped so a 1pt stroke never reads as a border (`UI/CLAUDE.md`).
    static let hairlineBoost = 2.0
    static let hairlineCap = 0.5
    /// `.hairline`: the bloom under the orb never goes above this, and reaches `bloomSize`.
    static let bloomCap = 0.12
    static let bloomSize: CGFloat = 120

    /// Peak alpha of the lip line for a state's strength.
    static func hairlinePeak(strength: Double) -> Double { min(hairlineCap, strength * hairlineBoost) }
    /// Peak alpha of the small bloom for a state's strength.
    static func bloomPeak(strength: Double) -> Double { min(bloomCap, strength) }

    /// Whether any light is drawn. Reduce Transparency removes all of it, for both looks, and
    /// so does a state with no hue or no strength (`.idle`, the Ready notice).
    static func lights(_ activity: NotchActivity, reduceTransparency: Bool) -> Bool {
        !reduceTransparency && activity.accent != nil && activity.glowStrength > 0
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Reduce Transparency means "no decorative translucency" — this whole view is
    /// exactly that, so it goes away rather than becoming opaque.
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var tint: Color? { activity.accent }
    private var strength: Double { activity.glowStrength }
    private var anchor: UnitPoint { activity.lightAnchor }
    private var isCentred: Bool { anchor == .center }

    var body: some View {
        ZStack {
            if let tint, Self.lights(activity, reduceTransparency: reduceTransparency) {
                switch style {
                case .haze:
                    bloom(tint)
                    bottomLip(tint)
                case .hairline:
                    orbBloom(tint)
                    lipHairline(tint)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        // Crossfade the whole light when the state changes — a hard cut between
        // ember and signal reads as a flicker on a black surface.
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: activity)
    }

    /// The source: an elliptical falloff anchored to the trailing edge, behind the
    /// orb.
    ///
    /// The falloff is deliberately front-loaded — most of the light is spent in the
    /// first third — so the tail is genuinely invisible by the time it reaches the
    /// transcript instead of laying a brown film over it. The last stop is `.clear`
    /// exactly at the frame edge: a gradient that lands on clear *short* of its
    /// frame leaves a visible seam on a black band.
    private func bloom(_ tint: Color) -> some View {
        EllipticalGradient(
            stops: [
                .init(color: tint.opacity(strength), location: 0),
                .init(color: tint.opacity(strength * 0.34), location: 0.32),
                .init(color: tint.opacity(strength * 0.10), location: 0.62),
                .init(color: .clear, location: 1),
            ],
            center: anchor,
            startRadiusFraction: 0,
            endRadiusFraction: 1
        )
        // A centred source needs the full width to fall off symmetrically;
        // anchored at an edge, half of the ellipse is off-surface anyway.
        .frame(width: isCentred ? Self.bloomWidth * 1.6 : Self.bloomWidth)
        .frame(maxWidth: .infinity, alignment: isCentred ? .center : .trailing)
    }

    /// `.hairline`: a small bloom behind the orb, no wider than `bloomSize`. The last stop
    /// is clear exactly at the frame edge, as in `bloom`.
    private func orbBloom(_ tint: Color) -> some View {
        let peak = Self.bloomPeak(strength: strength)
        return EllipticalGradient(
            stops: [
                .init(color: tint.opacity(peak), location: 0),
                .init(color: tint.opacity(peak * 0.34), location: 0.4),
                .init(color: .clear, location: 1),
            ],
            center: anchor,
            startRadiusFraction: 0,
            endRadiusFraction: 1
        )
        .frame(width: Self.bloomSize * (isCentred ? 2 : 1))
        .frame(maxWidth: .infinity, alignment: isCentred ? .center : .trailing)
    }

    /// `.hairline`: a `hairlineHeight` line on the bottom lip, brightest on the light's
    /// side and gone after `hairlineFade`. A centred source fades both ways.
    private func lipHairline(_ tint: Color) -> some View {
        let peak = Self.hairlinePeak(strength: strength)
        return LinearGradient(
            stops: isCentred
                ? [.init(color: .clear, location: 0),
                   .init(color: tint.opacity(peak), location: 0.5),
                   .init(color: .clear, location: 1)]
                : [.init(color: .clear, location: 0),
                   .init(color: tint.opacity(peak), location: 1)],
            startPoint: .leading,
            endPoint: .trailing
        )
        .frame(width: Self.hairlineFade * (isCentred ? 2 : 1), height: Self.hairlineHeight)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isCentred ? .bottom : .bottomTrailing)
    }

    /// A shallow wash along the bottom lip, so the light looks like it is inside
    /// the surface rather than painted on it — masked to fade out before it reaches
    /// the leading edge, where the words are.
    private func bottomLip(_ tint: Color) -> some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: tint.opacity(strength * 0.30), location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: Self.edgeHeight)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .mask { lipMask }
    }

    /// Confines the lip to the light's own side of the band: it falls off toward
    /// the leading edge for a trailing source, and toward both edges for a centred
    /// one. Either way it never reaches the words.
    private var lipMask: LinearGradient {
        LinearGradient(
            stops: isCentred
                ? [.init(color: .clear, location: 0),
                   .init(color: .black, location: 0.5),
                   .init(color: .clear, location: 1)]
                : [.init(color: .clear, location: 0),
                   .init(color: .black.opacity(0.35), location: 0.55),
                   .init(color: .black, location: 1)],
            startPoint: .leading,
            endPoint: .trailing
        )
    }
}
