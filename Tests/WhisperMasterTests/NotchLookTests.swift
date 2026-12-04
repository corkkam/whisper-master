import AppKit
import SwiftUI
import XCTest

@testable import WhisperMaster

/// The Look pass (notch PR 11): the tinted orb, the glow's two looks, the one button,
/// no seconds, the steady wing, and the warm colours. Each is a pure function, so a test
/// calls it and does not need a render.
final class NotchLookTests: XCTestCase {
    private let layout = NotchSurfaceLayout()
    private let geometry = NotchGeometry(notchWidth: 200, notchHeight: 37.5, screenWidth: 1512)

    private let everyActivity: [NotchActivity] = [
        .idle, .preparing, .listening, .transcribing, .polishing, .polished, .delivered, .failed,
        .readyNotice,
    ]

    private func rgb(_ color: Color) -> [Double] {
        let c = NSColor(color).usingColorSpace(.sRGB) ?? .white
        return [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)]
    }

    // MARK: - The orb tint

    @MainActor
    func testSetupDrawsEmberOnlyWhileTheMicCheckHoldsTheMic() {
        XCTAssertEqual(NotchOnboardingView.orbTint(figure: .listening, micCheckRunning: true), .ember)
        XCTAssertEqual(NotchOnboardingView.orbTint(figure: .listening, micCheckRunning: false), .bone,
                       "a granted Typing beat listens to nothing")
        XCTAssertEqual(NotchOnboardingView.orbTint(figure: .thinking, micCheckRunning: false), .bone)
        XCTAssertEqual(NotchOnboardingView.orbTint(figure: .working, micCheckRunning: false), .signal)
        XCTAssertEqual(NotchOnboardingView.orbTint(figure: .working, micCheckRunning: true), .signal)
    }

    func testTheOrbIsEmberOnlyWhileItListens() {
        XCTAssertEqual(OrbView.defaultTint(for: .listening), .ember)
        XCTAssertEqual(OrbView.defaultTint(for: .working), .signal)
        XCTAssertEqual(OrbView.defaultTint(for: .thinking), .signal)
    }

    func testTheThreeTintsAreThreeHues() {
        let hues = [OrbTint.ember, .signal, .bone].map { $0.options }
        XCTAssertEqual(Set(hues.map { $0.keys.sorted() }).count, 1, "one option bag shape")
        XCTAssertNotEqual(hues[0], hues[1])
        XCTAssertNotEqual(hues[1], hues[2])
        XCTAssertNotEqual(hues[0], hues[2])
    }

    func testTheTintCarriesTheTokenColour() {
        let options = OrbTint.ember.options
        let token = rgb(Theme.Ember.base)
        XCTAssertEqual(options["tintR"] ?? -1, token[0], accuracy: 0.002)
        XCTAssertEqual(options["tintG"] ?? -1, token[1], accuracy: 0.002)
        XCTAssertEqual(options["tintB"] ?? -1, token[2], accuracy: 0.002)
    }

    func testAnUntintedDotIsTheUpstreamGrayscale() {
        XCTAssertEqual(OrbEngine.ink(0.6, 0.8, [:]), Color(white: 0.6, opacity: 0.8))
    }

    /// A far dot keeps a floor of the hue. Without it ember turns brown and the far half of
    /// the sphere vanishes (the risk the decision names).
    func testATintedDotKeepsItsDepthShadingAndAFloor() {
        let options = OrbTint.ember.options
        let hue = rgb(Theme.Ember.base)
        let near = rgb(OrbEngine.ink(1, 1, options))
        let far = rgb(OrbEngine.ink(0, 1, options))
        for i in 0..<3 {
            XCTAssertEqual(near[i], hue[i], accuracy: 0.002, "the nearest dot is the full hue")
            XCTAssertEqual(far[i], hue[i] * OrbEngine.tintFloor, accuracy: 0.002)
        }
        XCTAssertEqual(OrbEngine.ink(0.5, 0.25, options), Color(.sRGB, red: hue[0] * 0.725, green: hue[1] * 0.725, blue: hue[2] * 0.725, opacity: 0.25))
    }

    // MARK: - The glow

    func testTheBandShipsTheHazeUntilARealBezelShowsTheHairline() {
        XCTAssertEqual(NotchGlow.shipped, .haze)
    }

    func testTheHairlineIsOnePointAndFadesOverOneHundredTwentyPoints() {
        XCTAssertEqual(NotchGlow.hairlineHeight, 1)
        XCTAssertEqual(NotchGlow.hairlineFade, 120)
        XCTAssertEqual(NotchGlow.bloomSize, 120)
    }

    func testNoStateLightsTheBloomAboveTwelvePercentOrTheLineAboveHalf() {
        for activity in everyActivity {
            XCTAssertLessThanOrEqual(NotchGlow.bloomPeak(strength: activity.glowStrength), 0.12)
            XCTAssertLessThanOrEqual(NotchGlow.hairlinePeak(strength: activity.glowStrength), 0.5)
        }
        XCTAssertEqual(NotchGlow.bloomPeak(strength: 0.22), 0.12, "the listening strength is capped")
        XCTAssertEqual(NotchGlow.bloomPeak(strength: 0.10), 0.10, "a quiet state is not raised")
    }

    func testReduceTransparencyDrawsNoLightForEitherLook() {
        for activity in everyActivity {
            XCTAssertFalse(NotchGlow.lights(activity, reduceTransparency: true), "\(activity)")
        }
        XCTAssertTrue(NotchGlow.lights(.listening, reduceTransparency: false))
        XCTAssertFalse(NotchGlow.lights(.idle, reduceTransparency: false))
        XCTAssertFalse(NotchGlow.lights(.readyNotice, reduceTransparency: false))
    }

    // MARK: - The one button

    func testEveryButtonIsTheSameHeightAndThePanelCardsChargeIt() {
        XCTAssertEqual(NotchButton.height, 24)
        XCTAssertEqual(NotchButton.spacing, 6)
        XCTAssertEqual(NotchAgentChoiceCard.Metrics.footer, NotchButton.height)
        XCTAssertEqual(NotchShedChoiceCard.Metrics.footer, NotchButton.height)
    }

    func testInkFollowsTheFillAndDangerNeverSitsOnBone() {
        XCTAssertEqual(NotchButton.ink(fill: .bone, danger: false, iconOnly: false), .surface)
        XCTAssertEqual(NotchButton.ink(fill: .bone, danger: true, iconOnly: false), .surface)
        XCTAssertEqual(NotchButton.ink(fill: .soft, danger: false, iconOnly: false), .text)
        XCTAssertEqual(NotchButton.ink(fill: .soft, danger: true, iconOnly: false), .danger)
        XCTAssertEqual(NotchButton.ink(fill: .none, danger: false, iconOnly: false), .text)
        XCTAssertEqual(NotchButton.ink(fill: .none, danger: false, iconOnly: true), .secondary)
        XCTAssertEqual(NotchButton.ink(fill: .none, danger: true, iconOnly: true), .danger)
    }

    /// The hover band's depth is its fixed parts plus the action row, so a change to the
    /// button height fails here until the two bases move with it.
    func testTheHoverBandChargesTheButtonHeight() {
        let quick = NotchQuickActionsLayout()
        XCTAssertEqual(quick.baseThickness, 116 + NotchButton.height)
        XCTAssertEqual(quick.uncaptionedBaseThickness, 90 + NotchButton.height)
        XCTAssertEqual(quick.thickness(rows: 1), 140)
        XCTAssertEqual(quick.thickness(rows: 1, captioned: false), 114)
    }

    // MARK: - No seconds

    func testARunningAgentTurnNeverShowsSeconds() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func label(_ secondsAgo: Int) -> String {
            AgentSession(
                id: "a", repo: "r", state: .running,
                turnStartedAt: Int64((now.timeIntervalSince1970 - Double(secondsAgo)) * 1000)
            ).statusLabel(now: now)
        }
        XCTAssertEqual(label(0), "Working")
        XCTAssertEqual(label(59), "Working")
        XCTAssertEqual(label(60), "Working 1m")
        XCTAssertEqual(label(20 * 60), "Working 20m")
        XCTAssertEqual(label(2 * 3600), "Working 2h")
    }

    func testTheCompactReplyDurationIsMinutesOrNothing() {
        XCTAssertNil(NotchAgentReplyBanner.compact(12))
        XCTAssertEqual(NotchAgentReplyBanner.compact(59.6), "1m", "rounds up, never says 0m")
        XCTAssertEqual(NotchAgentReplyBanner.compact(192), "3m")
        XCTAssertEqual(NotchAgentReplyBanner.compact(3600), "1h")
        XCTAssertEqual(NotchAgentReplyBanner.compact(4500), "1h 15m")
    }

    // MARK: - The wing only grows

    func testTheHighMarkGrowsAndNeverShrinksUntilReleased() {
        var hold = NotchWingHold()
        XCTAssertEqual(hold.mark, 0)
        hold.raise(to: 190)
        hold.raise(to: 160)
        XCTAssertEqual(hold.mark, 190, "a shorter caption does not pull the band in")
        hold.raise(to: 214)
        XCTAssertEqual(hold.mark, 214)
        hold.release()
        XCTAssertEqual(hold.mark, 0, "the next run sizes itself")
    }

    func testTheMarkIsAFloorUnderTheMeasuredWingAndUnderTheCap() {
        let floor = layout.wideSideExtension + 24
        XCTAssertEqual(layout.wideWing(forStateLabel: "", atLeast: floor), floor)
        XCTAssertGreaterThanOrEqual(layout.wideWing(forStateLabel: "Working", atLeast: floor), floor)
        XCTAssertEqual(
            layout.wideWing(forStateLabel: "", atLeast: 10_000), layout.maxStateLabelWing,
            "the cap still holds, so the panel is never outgrown")
        XCTAssertGreaterThan(
            layout.surfaceWidth(for: geometry, .wide, minimumWing: floor),
            layout.surfaceWidth(for: geometry, .wide))
        XCTAssertEqual(
            layout.surfaceWidth(for: geometry, .wide, minimumWing: 0),
            layout.surfaceWidth(for: geometry, .wide))
    }

    /// The pill view reports through these two calls, and `surfaceWidth` reads the mark back.
    @MainActor
    func testTheStateKeepsTheWingMarkAndTheSurfaceReadsItBack() {
        let state = AppState()
        let floor = layout.wideSideExtension + 24
        state.raiseNotchWing(to: floor)
        state.raiseNotchWing(to: layout.wideSideExtension)
        XCTAssertEqual(state.notchWingHold.mark, floor, "a shorter caption does not lower the mark")
        XCTAssertEqual(
            layout.surfaceWidth(for: geometry, .wide, minimumWing: state.notchWingHold.mark),
            layout.surfaceWidth(for: geometry, .wide, minimumWing: floor))
        state.releaseNotchWing()
        XCTAssertEqual(state.notchWingHold.mark, 0, "the bar closed")
    }

    /// The wiring: drawing the open bar must reach `raiseNotchWing`. A render runs the
    /// `onChange(initial:)` the view uses, so a view that stops reporting fails here.
    @MainActor
    func testTheOpenBarReportsItsWingToTheState() {
        let state = AppState()
        state.hidePillWhenIdle = false
        state.phase = .recording
        let panel = layout.panelSize(for: geometry)
        let view = DictationPillContent(state: state, geometry: geometry)
            .frame(width: panel.width, height: panel.height, alignment: .top)
            .environment(\.isSnapshot, true)
        XCTAssertEqual(state.notchWingHold.mark, 0)
        _ = ImageRenderer(content: view).nsImage
        XCTAssertGreaterThanOrEqual(state.notchWingHold.mark, layout.wideSideExtension)
    }

    /// The day row stays open after a run, so the band at rest must drop the run's mark.
    @MainActor
    func testABandAtRestDropsTheWingMarkOfTheRun() {
        let state = AppState()
        state.hidePillWhenIdle = false
        state.phase = .idle
        XCTAssertTrue(state.notchBand.isAtRest)
        let wide = layout.wideSideExtension + 80
        state.raiseNotchWing(to: wide)
        let panel = layout.panelSize(for: geometry)
        let view = DictationPillContent(state: state, geometry: geometry)
            .frame(width: panel.width, height: panel.height, alignment: .top)
            .environment(\.isSnapshot, true)
        _ = ImageRenderer(content: view).nsImage
        XCTAssertLessThan(state.notchWingHold.mark, wide, "the run's mark was not dropped at rest")
        XCTAssertFalse(NotchBand.listening.isAtRest)
        XCTAssertTrue(NotchBand.ambient.isAtRest)
    }

    // MARK: - Warm colours

    func testAnOverdueRingIsAmberAndNothingIsEmber() {
        XCTAssertEqual(NotchNowRow.ringTint(.reminderOverdue), Theme.Notch.warning)
        for kind in [NowItem.Kind.reminderSoon, .meetingNow, .meetingSoon, .nextEvent] {
            XCTAssertEqual(NotchNowRow.ringTint(kind), Theme.Notch.textSecondary)
        }
        XCTAssertNotEqual(NotchNowRow.ringTint(.reminderOverdue), Theme.Notch.accent)
    }
}
