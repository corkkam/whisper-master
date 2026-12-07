import AppKit
import SwiftUI

/// The Crew console's ink. The Stage is the one ink surface of a light-only window (decision
/// 2026-12-03), so every colour it draws is read from here. The fallback, an all-paper console,
/// is a change to these aliases and to nothing else.
enum CrewInk {
    static let surface = Theme.Notch.surface
    static let text = Theme.Notch.text
    static let secondary = Theme.Notch.textSecondary
    /// The floor for text on ink: 6.5 to 1.
    static let tertiary = Theme.Notch.textTertiary
    static let hairline = Theme.Notch.hairline
    static let control = Theme.Notch.controlFill
    static let sheen = Theme.Notch.glassSheen
    /// The machine: a run, a link that works, a gauge.
    static let machine = Theme.Signal.base
    /// The person: the voice and the primary button.
    static let person = Theme.Ember.base
    static let warning = Theme.Notch.warning
    static let danger = Theme.Notch.danger
    static let good = Theme.AgentFace.done(dark: true)
    static let bloomAlpha = Theme.Notch.bloomAlpha

    /// Every foreground the Stage draws text or a glyph in, for the contrast test.
    static let foregrounds: [(name: String, color: Color)] = [
        ("text", text), ("secondary", secondary), ("tertiary", tertiary), ("machine", machine),
        ("person", person), ("warning", warning), ("danger", danger), ("good", good),
    ]

    // MARK: Words and numbers

    static func money(_ usd: Double) -> String { String(format: "$%.2f", usd) }

    /// A percent as a whole number. The values come from the kit and the ledger, which are data: a
    /// huge or not-a-number value gives a number that fits, where `Int(_:)` would trap.
    static func percent(_ value: Double) -> Int {
        value.isFinite ? Int(min(max(value, -1000), 1000).rounded()) : 0
    }

    /// "now", "4 min", "2 h", "6 d". `precise` gives days a decimal: "5.9 d".
    static func age(_ seconds: TimeInterval, precise: Bool = false) -> String {
        let span = max(0, seconds)
        if span < 60 { return "now" }
        if span < 3600 { return "\(Int(span / 60)) min" }
        if span < 86400 { return "\(Int(span / 3600)) h" }
        let days = span / 86400
        return precise && days < 10 ? String(format: "%.1f d", days) : "\(Int(days)) d"
    }

    /// "4:17" from milliseconds.
    static func clock(ms: Int) -> String {
        let total = max(0, ms) / 1000
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// "101" from a pull request link, else nil.
    static func pullNumber(_ link: String) -> String? {
        guard let range = link.range(of: "/pull/") else { return nil }
        let digits = link[range.upperBound...].prefix { $0.isNumber }
        return digits.isEmpty ? nil : String(digits)
    }

    /// Reduce Motion, Low Power, a hot Mac or VoiceOver: one still frame per state, as the rail does.
    static func motionIsReduced() -> Bool {
        OnboardingMotionPolicy.resolve(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermal: ProcessInfo.processInfo.thermalState,
            voiceOver: NSWorkspace.shared.isVoiceOverEnabled
        ).layers == .still
    }
}

/// A capsule of mono type on ink: a gate tag, an adviser, a branch.
struct OnInkChip: View {
    let text: String
    var tint: Color = CrewInk.secondary

    init(_ text: String, tint: Color = CrewInk.secondary) {
        self.text = text
        self.tint = tint
    }

    var body: some View {
        Text(text)
            .font(Typography.monoSmall)
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule(style: .continuous).fill(CrewInk.control))
    }
}

/// The Stage's dotted grid: 14 pt apart, a dot 1.4 pt wide, the text colour at 14% where it is
/// strongest. It is static (one Canvas, no timeline) and fades out from `focus`.
struct CrewDotGrid: View {
    var focus: UnitPoint = .center

    var body: some View {
        Canvas { context, size in
            let pitch: CGFloat = 14
            let radius: CGFloat = 0.7
            var dots = Path()
            var y = pitch / 2
            while y < size.height {
                var x = pitch / 2
                while x < size.width {
                    dots.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
                    x += pitch
                }
                y += pitch
            }
            context.fill(dots, with: .color(CrewInk.text.opacity(0.14)))
        }
        .mask {
            EllipticalGradient(
                colors: [.black, .black.opacity(0.3)], center: focus, startRadiusFraction: 0.1, endRadiusFraction: 0.95)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Four corner brackets, inset from the edge: the one piece of furniture of the Stage's frame.
/// Static, one Canvas.
struct CrewCornerBrackets: View {
    var inset: CGFloat = 10
    var arm: CGFloat = 10

    var body: some View {
        Canvas { context, size in
            var path = Path()
            let (x0, y0, x1, y1) = (inset, inset, size.width - inset, size.height - inset)
            for (x, y, dx, dy) in [(x0, y0, arm, arm), (x1, y0, -arm, arm), (x0, y1, arm, -arm), (x1, y1, -arm, -arm)] {
                path.move(to: CGPoint(x: x + dx, y: y))
                path.addLine(to: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x, y: y + dy))
            }
            context.stroke(path, with: .color(CrewInk.tertiary.opacity(0.45)), style: StrokeStyle(lineWidth: 1, lineCap: .square))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The light inside the Stage, in the state's own hue: the stops of `NotchGlow` under the same
/// cap (`Theme.Notch.bloomAlpha`). It never loops. A change of state crossfades it on the house
/// curve, and Reduce Transparency removes it.
struct CrewStageBloom: View {
    let tint: Color?
    var focus: UnitPoint = .center

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            if let tint, !reduceTransparency {
                EllipticalGradient(
                    stops: [
                        .init(color: tint.opacity(CrewInk.bloomAlpha), location: 0),
                        .init(color: tint.opacity(CrewInk.bloomAlpha * 0.34), location: 0.32),
                        .init(color: tint.opacity(CrewInk.bloomAlpha * 0.10), location: 0.62),
                        .init(color: .clear, location: 1),
                    ],
                    center: focus, startRadiusFraction: 0, endRadiusFraction: 0.6)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: tint)
    }
}
