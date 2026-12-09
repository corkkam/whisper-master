import XCTest

@testable import WhisperMaster

/// How wide the black surface gets, and why the bar's width now follows its own
/// state word.
///
/// The bar's leading label lives in the **wing** beside the camera housing, and
/// `wideSideExtension` was a constant sized to the longest fixed caption
/// ("Dictating (hands-free)"). The assistant's captions carry a user-chosen
/// connector name, which has no bound — and a caption longer than the wing doesn't
/// truncate, it runs into the region the housing physically covers and its tail is
/// simply not on screen.
final class NotchSurfaceLayoutTests: XCTestCase {
    private let layout = NotchSurfaceLayout()
    /// A 14" MacBook Pro: notch ~200pt on a 1512pt display.
    private let geometry = NotchGeometry(notchWidth: 200, notchHeight: 37.5, screenWidth: 1512)

    func testAShortCaptionLeavesTheBarAtItsBaseWidth() {
        XCTAssertEqual(layout.wideWing(forStateLabel: "Dictating"), layout.wideSideExtension)
        XCTAssertEqual(
            layout.surfaceWidth(for: geometry, .wide, stateLabel: "Dictating"),
            layout.surfaceWidth(for: geometry, .wide))
    }

    /// The regression this exists for: a caption naming a long connection has to
    /// widen the band rather than disappear under the housing.
    func testALongConnectorCaptionWidensTheBar() {
        let long = "Checking Personal Google Calendar"
        XCTAssertGreaterThan(layout.wideWing(forStateLabel: long), layout.wideSideExtension)
        XCTAssertGreaterThan(
            layout.surfaceWidth(for: geometry, .wide, stateLabel: long),
            layout.surfaceWidth(for: geometry, .wide))
    }

    /// The wing has to actually clear the text it was measured for, or the growth
    /// buys nothing.
    func testTheGrownWingClearsTheLabelItWasMeasuredFor() {
        let long = "Checking Personal Google Calendar"
        let wing = layout.wideWing(forStateLabel: long)
        XCTAssertGreaterThanOrEqual(
            wing - NotchTranscriptRow.horizontalPadding,
            NotchTextMetrics.width(long))
    }

    /// Unbounded growth would clip against the panel and start swallowing menu-bar
    /// clicks either side of the notch, so the wing is capped.
    func testTheWingIsCapped() {
        let absurd = String(repeating: "Personal ", count: 40)
        XCTAssertEqual(layout.wideWing(forStateLabel: absurd), layout.maxStateLabelWing)
    }

    /// **The panel must fit the widest bar there can ever be.** It's sized once, at
    /// window creation, before any caption exists — size it to the base wing and the
    /// grown band is clipped by its own window, which would hide exactly the
    /// captions this feature adds.
    func testThePanelFitsTheWidestBarTheCaptionsCanProduce() {
        let panel = layout.panelSize(for: geometry).width
        let absurd = String(repeating: "Personal ", count: 40)
        XCTAssertGreaterThanOrEqual(
            panel, layout.surfaceWidth(for: geometry, .wide, stateLabel: absurd))
        XCTAssertGreaterThanOrEqual(
            panel, layout.surfaceWidth(for: geometry, .wide, stateLabel: "Checking Personal"))
    }

    /// The bar is still the one surface bounded by the display it's drawn on — a
    /// grown wing must not push it off a small screen.
    func testTheGrownBarStillFitsASmallDisplay() {
        let small = NotchGeometry(notchWidth: 180, notchHeight: 32, screenWidth: 640)
        let absurd = String(repeating: "Personal ", count: 40)
        XCTAssertLessThanOrEqual(
            layout.surfaceWidth(for: small, .wide, stateLabel: absurd),
            small.screenWidth - layout.wideScreenInset * 2)
    }

    /// Past the cap the label needs a ceiling of its own: the `HStack` alone only
    /// bounds it by the whole surface, whose middle is behind the housing.
    func testTheRowLabelIsBoundedByItsWing() {
        let wing = layout.wideWing(forStateLabel: "Checking Personal")
        XCTAssertLessThan(layout.rowLabelMaxWidth(for: geometry, wing: wing), wing)
    }

    /// **The trailing wing holds the longest moment word and Join.** In the day-only form on a
    /// notched display the host draws them side by side, so both must fit the base wing, or the
    /// pair runs under the right edge. "overdue" is the widest word and "in 15m" the widest
    /// countdown (the reminder horizon is 15 minutes). Join is its label plus 9pt padding each side.
    func testTheTrailingMomentAndJoinFitTheBaseWing() {
        let moment = max(NotchTextMetrics.width("overdue"), NotchTextMetrics.width("in 15m"))
        let join = NotchTextMetrics.width("Join") + 18
        let room = layout.wideSideExtension - NotchTranscriptRow.horizontalPadding - NotchTranscriptRow.gutter
        XCTAssertLessThanOrEqual(moment + 7 + join, room)
    }

    // MARK: - The camera housing

    /// **Nothing in the menu-bar row sits behind the camera housing.** The row has no
    /// dead-zone of its own: the label and the orb live in the two wings and the
    /// middle of the surface is the hardware, so a wing that is too short does not
    /// truncate anything, it hides it. This draws each piece of row content as a
    /// frame in the surface's own coordinates (origin top-left, the surface centred on
    /// the notch) and fails on any overlap with the housing.
    ///
    /// The frames mirror `NotchTranscriptRow`: the label starts at
    /// `horizontalPadding` and may grow to `rowLabelMaxWidth`, the orb ends
    /// `horizontalPadding` from the trailing edge. The label is taken at its ceiling,
    /// the widest it can ever be. The chip form (an ambient item beside a state word)
    /// is not drawn here, because the chip's own width is not a layout number.
    func testRowFormContentNeverIntersectsTheHousing() {
        let geometries: [(name: String, geometry: NotchGeometry)] = [
            ("200 x 37.5", NotchGeometry(notchWidth: 200, notchHeight: 37.5, screenWidth: 1512)),
            ("208 x 37.5", NotchGeometry(notchWidth: 208, notchHeight: 37.5, screenWidth: 1710)),
            ("180 x 32", NotchGeometry(notchWidth: 180, notchHeight: 32, screenWidth: 1440)),
        ]
        // No caption, the longest fixed one, a connector caption, and one past the cap.
        let labels = [
            "", "Dictating (hands-free)", "Checking Personal Google Calendar",
            String(repeating: "Personal ", count: 40),
        ]
        for (name, geometry) in geometries {
            for label in labels {
                let width = layout.surfaceWidth(for: geometry, .wide, stateLabel: label)
                let wing = layout.wideWing(forStateLabel: label)
                let rowHeight = layout.rowThickness(for: geometry)
                let inset = NotchTranscriptRow.horizontalPadding
                let housing = CGRect(
                    x: (width - geometry.notchWidth) / 2, y: 0,
                    width: geometry.notchWidth, height: geometry.notchHeight)
                let orb = layout.rowOrbDiameter(for: geometry)
                let content: [(String, CGRect)] = [
                    ("label", CGRect(
                        x: inset, y: layout.rowVerticalPadding,
                        width: layout.rowLabelMaxWidth(for: geometry, wing: wing),
                        height: rowHeight - layout.rowVerticalPadding * 2)),
                    ("orb", CGRect(
                        x: width - inset - orb, y: (rowHeight - orb) / 2, width: orb, height: orb)),
                ]
                for (piece, frame) in content {
                    XCTAssertFalse(
                        overlaps(frame, housing),
                        "\(piece) \(frame) is behind the housing \(housing) (\(name), caption \"\(label.prefix(24))\")")
                }
                // The check can fail: the same label frame, pushed 1pt right, hits it.
                if let label = content.first {
                    XCTAssertTrue(overlaps(label.1.offsetBy(dx: 1, dy: 0), housing), "\(name)")
                }
            }
        }
    }

    /// The delivered check sits in the orb's slot of the `.wide` row, so it is in the
    /// trailing wing, outside the camera housing on every notched Mac. It used to be one
    /// glyph centred in the `.glyph` surface, whose middle is the housing, so
    /// `pill-3-delivered` drew a black badge with nothing in it.
    func testTheDeliveredCheckmarkClearsTheHousing() {
        let glyph = NotchTranscriptRow.checkSize
        for geometry in [
            NotchGeometry(notchWidth: 200, notchHeight: 37.5, screenWidth: 1512),
            NotchGeometry(notchWidth: 208, notchHeight: 37.5, screenWidth: 1710),
            NotchGeometry(notchWidth: 180, notchHeight: 32, screenWidth: 1440),
        ] {
            let rowHeight = layout.rowThickness(for: geometry)
            func housing(in width: CGFloat) -> CGRect {
                CGRect(x: (width - geometry.notchWidth) / 2, y: 0,
                       width: geometry.notchWidth, height: geometry.notchHeight)
            }
            let width = layout.surfaceWidth(for: geometry, .wide)
            let orb = layout.rowOrbDiameter(for: geometry)
            let slot = CGRect(
                x: width - NotchTranscriptRow.horizontalPadding - orb, y: (rowHeight - orb) / 2,
                width: orb, height: orb)
            let check = CGRect(
                x: slot.midX - glyph / 2, y: slot.midY - glyph / 2, width: glyph, height: glyph)
            XCTAssertFalse(overlaps(check, housing(in: width)), "check \(check) is behind the housing")
            XCTAssertLessThanOrEqual(check.maxX, width, "check \(check) is off the surface")
            // The check can fail: the old badge, centred in the `.glyph` surface, is behind it.
            let badgeWidth = layout.surfaceWidth(for: geometry, .glyph)
            let badge = CGRect(
                x: (badgeWidth - glyph) / 2, y: (rowHeight - glyph) / 2, width: glyph, height: glyph)
            XCTAssertTrue(overlaps(badge, housing(in: badgeWidth)), "the control must hit the housing")
        }
    }

    /// The delivered light follows its check to the trailing wing. The failure line and the
    /// Ready notice have nothing there, so they stay centred.
    func testTheDeliveredLightSitsBehindTheCheck() {
        XCTAssertEqual(NotchActivity.delivered.lightAnchor, .trailing)
        XCTAssertEqual(NotchActivity.failed.lightAnchor, .center)
        XCTAssertEqual(NotchActivity.readyNotice.lightAnchor, .center)
    }

    /// **The x on the live bar has a 28pt target that clears the orb, the label and the housing.**
    /// The frames mirror `NotchTranscriptRow`: the x is a `.ring` `NotchButton`, one `gutter` before
    /// the orb, centred on the row, and its target is `NotchButton.hitTarget` square. The label is
    /// taken at its ceiling for the longest fixed caption, "Dictating (hands-free)", the caption the
    /// x is drawn beside. Three notched Macs and the notchless form.
    func testTheCancelControlClearsTheOrbTheLabelAndTheHousing() {
        let target = NotchButton.hitTarget
        XCTAssertGreaterThanOrEqual(target, 28)
        XCTAssertGreaterThanOrEqual(target, NotchButton.height, "the ring draws inside its target")
        let label = "Dictating (hands-free)"
        for (name, geometry) in [
            ("200 x 37.5", NotchGeometry(notchWidth: 200, notchHeight: 37.5, screenWidth: 1512)),
            ("208 x 37.5", NotchGeometry(notchWidth: 208, notchHeight: 37.5, screenWidth: 1710)),
            ("180 x 32", NotchGeometry(notchWidth: 180, notchHeight: 32, screenWidth: 1440)),
            ("no notch", NotchGeometry.none),
        ] {
            let width = layout.surfaceWidth(for: geometry, .wide, stateLabel: label)
            let wing = layout.wideWing(forStateLabel: label)
            let rowHeight = layout.rowThickness(for: geometry)
            let inset = NotchTranscriptRow.horizontalPadding
            let orbSide = layout.rowOrbDiameter(for: geometry)
            let orb = CGRect(x: width - inset - orbSide, y: (rowHeight - orbSide) / 2,
                             width: orbSide, height: orbSide)
            let x = CGRect(x: orb.minX - NotchTranscriptRow.gutter - target, y: (rowHeight - target) / 2,
                           width: target, height: target)
            let text = CGRect(
                x: inset, y: layout.rowVerticalPadding,
                width: layout.rowLabelMaxWidth(for: geometry, wing: wing),
                height: rowHeight - layout.rowVerticalPadding * 2)
            XCTAssertFalse(overlaps(x, orb), "x \(x) covers the orb \(orb) (\(name))")
            XCTAssertFalse(overlaps(x, text), "x \(x) covers the label \(text) (\(name))")
            XCTAssertGreaterThanOrEqual(x.minX, 0, name)
            if geometry.notchWidth > 0 {
                let housing = CGRect(x: (width - geometry.notchWidth) / 2, y: 0,
                                     width: geometry.notchWidth, height: geometry.notchHeight)
                XCTAssertFalse(overlaps(x, housing), "x \(x) is behind the housing \(housing) (\(name))")
                // The check can fail: the same target, one gutter and one target further left, hits it.
                XCTAssertTrue(overlaps(x.offsetBy(dx: -(target + NotchTranscriptRow.gutter) * 3, dy: 0), housing), name)
            }
        }
    }

    /// Whether two frames share area. Frames that only touch do not, which is how the
    /// label's right edge meets the housing's left edge when the wing is just enough.
    private func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        a.minX < b.maxX && b.minX < a.maxX && a.minY < b.maxY && b.minY < a.maxY
    }

    /// Banners and the badge are unaffected — only the bar reads the caption.
    func testOnlyTheBarWidthRespondsToTheStateLabel() {
        for kind in [NotchSurfaceWidth.glyph, .banner] {
            XCTAssertEqual(
                layout.surfaceWidth(for: geometry, kind, stateLabel: "Checking Personal Calendar"),
                layout.surfaceWidth(for: geometry, kind))
        }
    }
}
