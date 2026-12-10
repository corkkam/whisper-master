import XCTest
@testable import WhisperMaster

/// The capture marks: what is drawn is a pure function of `AppState`, so a test calls
/// `NotchCaptureMarks.marks(for:)` and does not need a render.
@MainActor
final class NotchCaptureMarksTests: XCTestCase {
    private let layout = NotchSurfaceLayout()
    private let started = Date(timeIntervalSince1970: 1_800_000_000)

    private func capture(_ state: AppState) {
        state.meetings.seedSessionForSnapshot(
            MeetingSession(
                call: DetectedCall(name: "Google Meet", bundleFamily: "com.google.Chrome",
                                   calendarTitle: "Weekly sync"),
                now: started))
    }

    private func approval(_ state: AppState) {
        state.approvals.seedPendingForSnapshot(
            PendingApproval(
                tool: "create_calendar_event", instanceID: UUID(), instanceLabel: "Personal",
                target: "Personal", arguments: ["title": "Work"]))
    }

    // MARK: - What is drawn

    func testNothingIsDrawnWithoutACapture() {
        let state = AppState()
        XCTAssertEqual(NotchCaptureMarks.marks(for: state), NotchCaptureMarks.Marks())
        state.phase = .recording
        XCTAssertEqual(NotchCaptureMarks.marks(for: state), NotchCaptureMarks.Marks())
    }

    func testTheLeadingMarkFollowsTheCaptureSession() {
        let state = AppState()
        capture(state)
        XCTAssertEqual(NotchCaptureMarks.marks(for: state).leading?.since, started)
        // It ignores both switches the day item obeys.
        state.hidePillWhenIdle = true
        XCTAssertNotNil(NotchCaptureMarks.marks(for: state).leading)
    }

    func testTheTrailingMarkIsADictationHiddenBehindABand() {
        let state = AppState()
        state.phase = .recording
        XCTAssertNil(NotchCaptureMarks.marks(for: state).trailing, "no band, the row shows it")
        approval(state)
        XCTAssertEqual(NotchCaptureMarks.marks(for: state).trailing?.label, "Dictating")
        // It does not need a capture session.
        XCTAssertNil(NotchCaptureMarks.marks(for: state).leading)
    }

    func testTheTrailingMarkIsOnlyForARecording() {
        let state = AppState()
        approval(state)
        for phase: RecordingPhase in [.idle, .preparingModels, .stopping, .failed("no mic")] {
            state.phase = phase
            XCTAssertNil(NotchCaptureMarks.marks(for: state).trailing, "\(phase)")
        }
        state.phase = .recording
        XCTAssertNotNil(NotchCaptureMarks.marks(for: state).trailing)
    }

    func testTheTrailingMarkNamesHandsFreeTheWayTheRowDoes() {
        let state = AppState()
        approval(state)
        state.phase = .recording
        state.handsFreeActive = true
        XCTAssertEqual(
            NotchCaptureMarks.marks(for: state).trailing?.label, "Dictating (hands-free)")
    }

    /// The choice card shows both marks, on a display with no notch too: the band keeps a
    /// strip for them above the question (`NotchSurfaceLayout.markStrip`).
    func testAChoiceCardShowsTheMarks() {
        let state = AppState()
        capture(state)
        state.phase = .recording
        state.agents.seedForSnapshot(
            ask: .choice(
                AgentChoice(
                    requestID: "r", questions: [
                        .init(text: "Which?", header: "Pick", multiSelect: false, options: ["A", "B"])
                    ], context: "repo")),
            sessions: [])
        XCTAssertEqual(NotchCaptureMarks.marks(for: state).leading?.since, started)
        XCTAssertEqual(NotchCaptureMarks.marks(for: state).trailing?.label, "Dictating")
    }

    private func meeting(_ title: String, startsIn offset: TimeInterval, now: Date) -> DayEvent {
        DayEvent(
            id: title, title: title, start: now.addingTimeInterval(offset),
            end: now.addingTimeInterval(offset + 3600), isAllDay: false, calendarTitle: "Work",
            sourceTitle: "Google", instanceLabel: "Work",
            joinURL: URL(string: "https://acme.zoom.us/j/9182736450"))
    }

    /// The dot is passive. The item beside it keeps its checkbox and its Join pill, and the
    /// window stays interactive for them.
    func testTheDotTakesNoClickAndTheItemBesideItKeepsItsOwn() {
        let state = AppState()
        let now = AppClock.now
        state.now.seed(events: [meeting("Design review", startsIn: 6 * 60, now: now)], now: now)
        XCTAssertTrue(state.ambientRowTakesClicks, "the Join pill takes the click without a capture")
        capture(state)
        XCTAssertTrue(state.ambientRowTakesClicks, "and still takes it beside the dot")
        XCTAssertNotNil(NotchCaptureMarks.marks(for: state).leading, "the dot is drawn either way")
    }

    func testARunningMeetingIsNotNamedBesideTheDot() {
        let state = AppState()
        let now = AppClock.now
        state.now.seed(events: [meeting("Standup", startsIn: -120, now: now)], now: now)
        XCTAssertTrue(state.ambientRowTakesClicks, "its Join pill, with no capture")
        capture(state)
        XCTAssertFalse(state.now.item(capturing: state.meetings.holdsCapture) != nil)
        XCTAssertFalse(state.ambientRowTakesClicks, "the dot stands alone and takes no click")
    }

    // MARK: - Words

    func testMinutesAreWholeAndNeverNegative() {
        let start = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(NotchCaptureMarks.minutes(since: start, now: start.addingTimeInterval(59)), 0)
        XCTAssertEqual(NotchCaptureMarks.minutes(since: start, now: start.addingTimeInterval(61)), 1)
        XCTAssertEqual(NotchCaptureMarks.minutes(since: start, now: start.addingTimeInterval(-30)), 0)
    }

    func testTheWingReadsRecUnderAnHourAndTheHoursAbove() {
        XCTAssertEqual(NotchCaptureMarks.wingLabel(minutes: 0), "Rec 0m")
        XCTAssertEqual(NotchCaptureMarks.wingLabel(minutes: 12), "Rec 12m")
        XCTAssertEqual(NotchCaptureMarks.wingLabel(minutes: 59), "Rec 59m")
        XCTAssertEqual(NotchCaptureMarks.wingLabel(minutes: 60), "1h 00m")
        XCTAssertEqual(NotchCaptureMarks.wingLabel(minutes: 72), "1h 12m")
        XCTAssertEqual(NotchCaptureMarks.wingLabel(minutes: 605), "10h 05m")
    }

    func testTheHeadlineAndTheSpokenLine() {
        XCTAssertEqual(NotchCaptureMarks.headline(minutes: 12), "Recording meeting notes \u{00B7} 12m")
        XCTAssertEqual(NotchCaptureMarks.spoken(minutes: 12), "Recording meeting notes, 12 minutes")
        XCTAssertEqual(NotchCaptureMarks.spoken(minutes: 1), "Recording meeting notes, 1 minute")
        XCTAssertEqual(NotchCaptureMarks.spoken(minutes: 60), "Recording meeting notes, 1 hour")
        XCTAssertEqual(
            NotchCaptureMarks.spoken(minutes: 72), "Recording meeting notes, 1 hour 12 minutes")
    }

    func testTheSizingLabelIsAsWideAsAnyLabelTheWingShows() {
        let widest = NotchTextMetrics.width(NotchCaptureMarks.sizingLabel)
        for minutes in [0, 7, 12, 38, 59] {
            XCTAssertLessThanOrEqual(
                NotchTextMetrics.width(NotchCaptureMarks.wingLabel(minutes: minutes)), widest + 0.5,
                "\(minutes)")
        }
        for minutes in [60, 72, 605] {
            XCTAssertLessThanOrEqual(
                NotchTextMetrics.width(NotchCaptureMarks.wingLabel(minutes: minutes)), widest + 0.5,
                "\(minutes)")
        }
    }

    // MARK: - The dot's click target

    /// The dot is the one mark that takes a click, and its target is 28pt square, centred on the dot.
    func testTheDotTargetIs28ptAndCentredOnTheDot() {
        XCTAssertEqual(NotchCaptureMarks.hitTarget, 28)
        XCTAssertEqual(NotchCaptureMarks.hitTarget, NotchButton.hitTarget, "the same target as the x on the bar")
        for surface in [NotchSurfaceWidth.glyph, .banner, .wide] {
            let inset = NotchCaptureMarks.leadingInset(surface: surface, layout: layout)
            let leading = NotchCaptureMarks.dotTargetLeading(surface: surface, layout: layout)
            XCTAssertEqual(leading + NotchCaptureMarks.hitTarget / 2, inset + NotchCaptureMarks.dot / 2,
                           accuracy: 0.01, "\(surface)")
            XCTAssertGreaterThanOrEqual(leading, 0, "\(surface): the target starts inside the surface")
        }
    }

    /// Beyond the badge, the target stays in its wing, out of the housing.
    func testTheDotTargetStaysOutOfTheHousingBeyondTheBadge() {
        for geometry in [NotchGeometry(notchWidth: 200, notchHeight: 37.5, screenWidth: 1512),
                         NotchGeometry(notchWidth: 180, notchHeight: 32, screenWidth: 1440)] {
            for surface in [NotchSurfaceWidth.banner, .wide] {
                let wing = (layout.surfaceWidth(for: geometry, surface) - geometry.notchWidth) / 2
                let leading = NotchCaptureMarks.dotTargetLeading(surface: surface, layout: layout)
                XCTAssertLessThanOrEqual(leading + NotchCaptureMarks.hitTarget, wing, "\(surface)")
            }
        }
    }

    // MARK: - Where it sits

    private func overlaps(_ a: CGRect, _ b: CGRect) -> Bool { a.intersects(b) }

    /// The leading mark stays in its wing, clear of the camera housing, on the resting
    /// surface and on the wide bar with its label.
    func testTheLeadingMarkNeverIntersectsTheHousing() {
        let geometries: [(name: String, geometry: NotchGeometry)] = [
            ("200 x 37.5", NotchGeometry(notchWidth: 200, notchHeight: 37.5, screenWidth: 1512)),
            ("208 x 37.5", NotchGeometry(notchWidth: 208, notchHeight: 37.5, screenWidth: 1710)),
            ("180 x 32", NotchGeometry(notchWidth: 180, notchHeight: 32, screenWidth: 1440)),
        ]
        let forms: [(surface: NotchSurfaceWidth, label: String, showsLabel: Bool)] = [
            (.glyph, "", false),
            (.wide, NotchCaptureMarks.sizingLabel, true),
            (.wide, "Dictating (hands-free)", true),
        ]
        for (name, geometry) in geometries {
            for form in forms {
                let width = layout.surfaceWidth(for: geometry, form.surface, stateLabel: form.label)
                let inset = NotchCaptureMarks.leadingInset(surface: form.surface, layout: layout)
                let mark = CGRect(
                    x: inset, y: 0,
                    width: NotchCaptureMarks.leadingWidth(showsLabel: form.showsLabel),
                    height: layout.rowThickness(for: geometry))
                let housing = CGRect(
                    x: (width - geometry.notchWidth) / 2, y: 0,
                    width: geometry.notchWidth, height: geometry.notchHeight)
                XCTAssertFalse(
                    overlaps(mark, housing),
                    "\(mark) is behind the housing \(housing) (\(name), \(form.surface))")
                // The check can fail: the same mark pushed to the housing edge hits it.
                XCTAssertTrue(overlaps(mark.offsetBy(dx: housing.minX - mark.minX, dy: 0), housing))
            }
        }
    }

    /// With no notch there is no dead-zone, so a band that shows a mark starts its content
    /// below the marks, with 6pt of air between them.
    func testWithoutANotchTheMarksClearTheBandContent() {
        let geometry = NotchGeometry.none
        let row = layout.rowThickness(for: geometry)
        let width = layout.surfaceWidth(for: geometry, .wide)
        let strip = layout.markStrip(for: geometry, showsMark: true)
        let content = CGRect(
            x: 0, y: geometry.notchHeight + strip, width: width, height: layout.bannerThickness)
        // Each mark is centred in the row the overlay is framed to: the dot, the "Rec 12m"
        // line, the orb, and the row itself as the outer bound.
        let heights = [
            NotchCaptureMarks.dot, NotchTextMetrics.lineHeight, layout.rowOrbDiameter(for: geometry), row,
        ]
        for height in heights {
            let mark = CGRect(x: 0, y: (row - height) / 2, width: width, height: height)
            XCTAssertFalse(overlaps(mark, content), "\(mark) is over the band content \(content)")
            XCTAssertGreaterThanOrEqual(content.minY - mark.maxY, 6, "the \(height)pt mark")
            // The check can fail: with no strip the content starts at the top edge, under the mark.
            XCTAssertTrue(overlaps(mark, content.offsetBy(dx: 0, dy: -strip)))
        }
        // The panel is sized with the strip, so the tallest band and its strip still fit.
        XCTAssertGreaterThanOrEqual(
            layout.panelSize(for: geometry).height,
            geometry.notchHeight + strip + NotchAgentPanel.maxThickness(banner: layout.bannerThickness))
    }

    /// A notched display draws the marks in its dead-zone, and a band with no mark needs no
    /// room, so neither keeps the strip.
    func testOnlyABandWithAMarkOnADisplayWithoutANotchKeepsTheStrip() {
        let notched = NotchGeometry(notchWidth: 200, notchHeight: 37.5, screenWidth: 1512)
        XCTAssertEqual(layout.markStrip(for: notched, showsMark: true), 0)
        XCTAssertEqual(layout.markStrip(for: .none, showsMark: false), 0)
        XCTAssertEqual(layout.markStrip(for: .none, showsMark: true), layout.captureMarkStrip)
    }
}
