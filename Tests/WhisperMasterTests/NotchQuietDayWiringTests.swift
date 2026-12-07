import XCTest

@testable import WhisperMaster

/// Three wirings of the quiet-day change live in a SwiftUI closure or a private view, which a unit
/// test cannot click. These read the source, as `CrewInkContrastTests` does. They pin the call,
/// not the layout. `NowStoreJoinTests` pins what the call does.
final class NotchQuietDayWiringTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(
            contentsOf: root.appendingPathComponent("Sources/WhisperMaster/" + path), encoding: .utf8)
    }

    /// The two Join buttons that open a meeting both hide it on the notch row.
    func testBothJoinButtonsHideTheEventOnTheNotchRow() throws {
        XCTAssertTrue(try source("UI/DictationPillContent.swift").contains("state.now.hideJoined(nowItem)"),
                      "the notch row's Join")
        XCTAssertTrue(
            try source("UI/QuickActions/NotchDayTimelineColumn.swift").contains("onJoined(event)"),
            "the hover Today row's Join")
        XCTAssertTrue(
            try source("UI/QuickActions/NotchQuickActionsView.swift").contains("model.state.now.hideJoined("),
            "the hover panel hands the event to the store")
    }

    /// The day-only row follows the housing: with a notch the moment word rides the trailing wing and
    /// the title gets the leading wing, with none the title has no wing cap. The layout itself is
    /// in `testTheTrailingMomentAndJoinFitTheBaseWing` and the renders.
    func testTheDayOnlyRowFollowsTheHousing() throws {
        let pill = try source("UI/DictationPillContent.swift")
        for line in [
            "showsMoment: !housingSeparatesWings",
            "ambientSlot.trailingMoment",
            "showAmbientOnly && !housingSeparatesWings ? nil : rowLabelMaxWidth",
        ] {
            XCTAssertTrue(pill.contains(line), line)
        }
    }

    /// One setting has one name. The hover tab's third switch row is the Settings page's switch.
    func testTheHoverTabAndTheSettingsPageNameTheSoundSwitchTheSame() throws {
        let name = "Play start / stop sound"
        XCTAssertTrue(
            try source("UI/QuickActions/NotchQuickActionsView.swift")
                .contains("NotchSwitchRow(title: \"\(name)\", isOn: $state.soundEnabled)"))
        XCTAssertTrue(
            try source("UI/Settings/RecordingSettingsView.swift").contains("SettingsRow(\"\(name)\""))
        XCTAssertEqual(NotchQuickActionsModel.settingsRowCount, 4, "three switch rows and the push-to-talk line")
    }
}
