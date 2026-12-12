import SwiftUI

/// "Recording meeting notes · 12m   [Stop and save notes] [Show live notes]" — the second step of
/// stopping a meeting from the notch. The first is a click on the dot (`NotchMeetingDotTarget`).
///
/// It is `NotchBand.meetingStop`, directly below the two consent cards, and it closes by itself: after
/// 8 s (`AppState.meetingStopWindow`), on Escape, on a second click on the dot, or when a button is
/// pressed. It has no dismiss control of its own. Stop is the one action it exists for, so it is the
/// bone button, and the live window is the quiet one. Two steps, because a click that stops a
/// meeting cannot be undone, and one wrong click in the menu bar would split a meeting into two notes.
struct NotchMeetingStopBanner: View {
    let since: Date
    let onStop: () -> Void
    let onShowLive: () -> Void

    static let stopLabel = "Stop and save notes"
    static let showLabel = "Show live notes"
    static let stopFill = NotchButton.Fill.bone
    static let showFill = NotchButton.Fill.soft

    /// The hover line's words, in whole minutes (`NotchCaptureMarks.headline`).
    static func title(since: Date, now: Date) -> String {
        NotchCaptureMarks.headline(minutes: NotchCaptureMarks.minutes(since: since, now: now))
    }

    var body: some View {
        // Re-read once a minute, as the wing and the hover line are. Nothing here counts seconds.
        TimelineView(.periodic(from: since, by: 60)) { _ in
            let now = AppClock.now
            NotchBannerRow(
                icon: "record.circle",
                title: Self.title(since: since, now: now),
                accessibilityText: NotchCaptureMarks.spoken(
                    minutes: NotchCaptureMarks.minutes(since: since, now: now)),
                subtitle: { EmptyView() },
                trailing: {
                    Spacer(minLength: Theme.Space.sm)
                    NotchButton(Self.stopLabel, fill: Self.stopFill, action: onStop)
                    NotchButton(Self.showLabel, fill: Self.showFill, action: onShowLive)
                })
        }
    }
}
