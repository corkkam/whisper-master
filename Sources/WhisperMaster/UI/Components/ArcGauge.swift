import SwiftUI

/// A flat-bottomed half-circle gauge. The track is a full semicircle and the fill sweeps
/// left to right in proportion to `progress` (0 to 1). `tick` marks a fraction across the track,
/// and `unknown` draws a dashed track with no fill and no tick, for a reading that cannot be trusted.
/// Every colour is a parameter: the defaults are the paper look of the Insights page, and the
/// Crew console's Stage passes its ink tokens.
struct ArcGauge: View {
    let progress: Double
    var track: Color = Theme.surfaceSunken
    var fill: Color = Theme.accent2
    var tick: Double?
    var tickColor: Color = Theme.textPrimary
    var unknown = false
    var unknownTrack: Color = Theme.textTertiary
    var lineWidth: CGFloat = 7

    var body: some View {
        ZStack {
            if unknown {
                ArcShape(progress: 1)
                    .stroke(unknownTrack, style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [5, 7]))
            } else {
                ArcShape(progress: 1)
                    .stroke(track, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                ArcShape(progress: Self.clamp(progress))
                    .stroke(fill, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                if let tick {
                    ArcTick(at: Self.clamp(tick), reach: lineWidth / 2 + 3)
                        .stroke(tickColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func clamp(_ value: Double) -> Double { max(0, min(1, value)) }

    /// Centre on the bottom edge so the arc bulges upward. In SwiftUI's y-down space,
    /// sweeping 180 to 360 degrees traces left, top, right.
    fileprivate static func geometry(in rect: CGRect) -> (center: CGPoint, radius: CGFloat) {
        (CGPoint(x: rect.midX, y: rect.maxY - 2), max(1, min(rect.width / 2, rect.height) - 4))
    }

    private struct ArcShape: Shape {
        let progress: Double

        func path(in rect: CGRect) -> Path {
            var path = Path()
            let (center, radius) = ArcGauge.geometry(in: rect)
            path.addArc(center: center, radius: radius, startAngle: .degrees(180),
                        endAngle: .degrees(180 + 180 * progress), clockwise: false)
            return path
        }
    }

    /// A short line across the track at one fraction of the sweep.
    private struct ArcTick: Shape {
        let at: Double
        let reach: CGFloat

        func path(in rect: CGRect) -> Path {
            let (center, radius) = ArcGauge.geometry(in: rect)
            let angle = Angle.degrees(180 + 180 * at).radians
            let (dx, dy) = (CGFloat(cos(angle)), CGFloat(sin(angle)))
            var path = Path()
            path.move(to: CGPoint(x: center.x + dx * (radius - reach), y: center.y + dy * (radius - reach)))
            path.addLine(to: CGPoint(x: center.x + dx * (radius + reach), y: center.y + dy * (radius + reach)))
            return path
        }
    }
}
