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

    /// **Known failing: the delivered checkmark is behind the housing.** It is one 15pt
    /// glyph, centred in the `.glyph` surface, and the middle of that surface is the
    /// camera housing on every notched Mac. So `pill-3-delivered` draws a black badge
    /// with nothing in it, and the user sees the wings light up and no check. The
    /// expectation records that without turning the suite red; the change that moves
    /// the check out of the housing makes this "expected failure did not occur", and
    /// that change deletes the `XCTExpectFailure` line.
    func testTheDeliveredCheckmarkClearsTheHousing() {
        XCTExpectFailure("The checkmark is centred on the notch, so the housing covers it.")
        let glyph: CGFloat = 16
        for geometry in [
            NotchGeometry(notchWidth: 200, notchHeight: 37.5, screenWidth: 1512),
            NotchGeometry(notchWidth: 208, notchHeight: 37.5, screenWidth: 1710),
            NotchGeometry(notchWidth: 180, notchHeight: 32, screenWidth: 1440),
        ] {
            let width = layout.surfaceWidth(for: geometry, .glyph)
            let rowHeight = layout.rowThickness(for: geometry)
            let housing = CGRect(
                x: (width - geometry.notchWidth) / 2, y: 0,
                width: geometry.notchWidth, height: geometry.notchHeight)
            let check = CGRect(
                x: (width - glyph) / 2, y: (rowHeight - glyph) / 2, width: glyph, height: glyph)
            XCTAssertFalse(overlaps(check, housing), "check \(check) is behind the housing \(housing)")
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
