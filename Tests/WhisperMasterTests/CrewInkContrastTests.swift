import AppKit
import SwiftUI
import XCTest

@testable import WhisperMaster

/// The Crew console's ink at WCAG ratios, and the rules that keep the Stage on its own palette.
/// Every foreground the Stage draws reads at 4.5 to 1 or more on the ink, and tertiary text
/// still does under the strongest bloom. The grep tests read the source, as CrewDocsTests does.
final class CrewInkContrastTests: XCTestCase {
    private typealias RGBA = (r: Double, g: Double, b: Double, a: Double)

    private func rgba(_ color: Color) -> RGBA {
        let ns = NSColor(color).usingColorSpace(.sRGB)!
        return (Double(ns.redComponent), Double(ns.greenComponent), Double(ns.blueComponent), Double(ns.alphaComponent))
    }

    /// `top` drawn over an opaque `bottom`.
    private func over(_ top: RGBA, _ bottom: RGBA) -> RGBA {
        let a = top.a
        return (top.r * a + bottom.r * (1 - a), top.g * a + bottom.g * (1 - a), top.b * a + bottom.b * (1 - a), 1)
    }

    private func luminance(_ c: RGBA) -> Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    private func ratio(_ foreground: Color, on background: RGBA) -> Double {
        let lf = luminance(over(rgba(foreground), background))
        let lb = luminance(background)
        return (max(lf, lb) + 0.05) / (min(lf, lb) + 0.05)
    }

    private var surface: RGBA { rgba(CrewInk.surface) }

    func testTheInkIsTheNotchSurface() {
        let ours = rgba(CrewInk.surface), theirs = rgba(Theme.Notch.surface)
        XCTAssertEqual(ours.r, theirs.r, accuracy: 0.001)
        XCTAssertEqual(ours.g, theirs.g, accuracy: 0.001)
        XCTAssertEqual(ours.b, theirs.b, accuracy: 0.001)
    }

    func testEveryInkForegroundReadsOnTheSurface() {
        XCTAssertFalse(CrewInk.foregrounds.isEmpty)
        for (name, color) in CrewInk.foregrounds {
            XCTAssertGreaterThanOrEqual(ratio(color, on: surface), 4.5, name)
        }
    }

    /// The glass sheen (white at 0.07 at its top stop) lies along the top edge, where the header text sits.
    func testEveryInkForegroundReadsUnderTheSheen() {
        let sheen = over(rgba(Color.white.opacity(0.07)), surface)
        for (name, color) in CrewInk.foregrounds {
            XCTAssertGreaterThanOrEqual(ratio(color, on: sheen), 4.5, name + " under the sheen")
        }
    }

    /// The bloom is strongest at its centre, and the telemetry (tertiary) sits near the centre of an
    /// idle or running Stage. Machine, warning and danger are the three tones.
    func testTertiaryTextReadsUnderTheStrongestBloom() {
        for (name, tint) in [("machine", CrewInk.machine), ("warning", CrewInk.warning), ("danger", CrewInk.danger)] {
            let lit = over(rgba(tint.opacity(CrewInk.bloomAlpha)), surface)
            XCTAssertGreaterThanOrEqual(ratio(CrewInk.tertiary, on: lit), 4.5, name + " bloom")
            XCTAssertGreaterThanOrEqual(ratio(CrewInk.secondary, on: lit), 4.5, name + " bloom, secondary")
        }
    }

    func testTheBloomStaysUnderTheNotchCap() {
        XCTAssertLessThanOrEqual(CrewInk.bloomAlpha, 0.22)
    }

    // MARK: The source rules

    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent("Sources/WhisperMaster/" + path), encoding: .utf8)
    }

    /// The code of a file, without its comments: a doc line may name what the view does not use.
    private func code(_ path: String) throws -> String {
        try source(path).split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    private let inkViews = [
        "UI/Crew/CrewStageView.swift", "UI/Crew/CrewConstellation.swift",
        "UI/Crew/CrewPlanSummary.swift", "UI/Crew/CrewPlanDetails.swift", "UI/Crew/CrewInk.swift",
        "UI/Crew/CrewTraceStrip.swift",
    ]

    func testInkViewsUseNoPaperComponentAndNoPaperToken() throws {
        let banned = [
            "KickerLabel", "StatusPill", #"(?<![A-Za-z])Chip\("#, "StatTile", "ThemeToggle", "textFaint",
            #"Theme\.accent"#, #"Theme\.text"#, #"\.card\("#, "glassCard", "glassTile", "glassPanel",
        ]
        for path in inkViews {
            let text = try code(path)
            for pattern in banned {
                let found = text.range(of: pattern, options: .regularExpression) != nil
                XCTAssertFalse(found, "\(path) uses \(pattern)")
            }
        }
    }

    /// One `.onDarkSurface()` for the whole Stage, at its root.
    func testTheStageAppliesOnDarkSurfaceOnce() throws {
        var count = 0
        for path in inkViews + ["UI/Crew/CrewConsoleView.swift", "UI/Crew/CrewHeaderStrip.swift", "UI/Crew/CrewComposer.swift",
                                "UI/Crew/CrewSetupStage.swift", "UI/Crew/CrewTaskList.swift", "UI/Crew/CrewLimitsCard.swift"] {
            count += try code(path).components(separatedBy: ".onDarkSurface()").count - 1
        }
        XCTAssertEqual(count, 1)
        XCTAssertTrue(try code("UI/Crew/CrewStageView.swift").contains(".onDarkSurface()"))
    }

    /// The lead's face is the only thing that loops, and the face draws its own timeline.
    func testNoLoopingAnimationInTheConsoleViews() throws {
        for path in ["UI/Crew/CrewConsoleView.swift", "UI/Crew/CrewHeaderStrip.swift", "UI/Crew/CrewComposer.swift",
                     "UI/Crew/CrewStageView.swift", "UI/Crew/CrewSetupStage.swift", "UI/Crew/CrewConstellation.swift",
                     "UI/Crew/CrewPlanSummary.swift", "UI/Crew/CrewPlanDetails.swift", "UI/Crew/CrewTaskList.swift",
                     "UI/Crew/CrewLimitsCard.swift", "UI/Crew/CrewInk.swift", "UI/Crew/CrewTraceStrip.swift",
                     "UI/Components/ArcGauge.swift"] {
            let text = try code(path)
            for pattern in ["repeatForever", "TimelineView", "scaleEffect", "Timer.publish"] {
                XCTAssertFalse(text.contains(pattern), "\(path) uses \(pattern)")
            }
        }
    }

    /// The Insights page draws its gauge through the shared arc, and keeps no copy of it.
    func testInsightsDrawsItsGaugeThroughArcGauge() throws {
        let text = try code("UI/Settings/InsightsSettingsView.swift")
        XCTAssertTrue(text.contains("ArcGauge("))
        XCTAssertFalse(text.contains("GaugeArc"))
    }
}
