import SwiftUI

/// What the notch says about a capture, whatever else it is showing.
///
/// **A capture session exists, so the notch shows it.** Not "the mic is open": a meeting
/// session is made before the mic is up, and it stays until `MeetingSession.stop` has
/// returned (`MeetingController.holdsCapture`). No band hides it. This is one overlay on
/// the black surface, drawn in the strip beside the camera housing, so the same two marks
/// land on the row, on the resting surface and on the top row of a band:
///
/// - **Leading: a meeting is being recorded.** A still 8pt ember dot, and while the
///   surface is the wide bar the label "Rec 12m". When the day has an item (a meeting
///   about to start, a late reminder), the dot is its prefix and the label goes: the wing
///   has room for one of them. The leading wing holds context, the trailing wing holds
///   the live state.
/// - **Trailing: a dictation is recording behind a band.** The state chip and the orb,
///   for the bands that hide the dictation row: the connector approval card and the
///   coding-agent ask (a permission, a choice, a Crew ask). Only while `phase ==
///   .recording`, never for preparing, stopping or a failure.
///
/// The trailing mark never takes a click. The leading dot does, in a 28pt target
/// (`NotchMeetingDotTarget`) that opens the stop band (`NotchMeetingStopBanner`). The marks
/// stay non-hittable themselves, and the target is a separate view over the surface. Both ignore
/// `hidePillWhenIdle` and `nowSurfaceEnabled`.
struct NotchCaptureMarks: View {
    struct Leading: Equatable { let since: Date }
    struct Trailing: Equatable { let label: String }

    struct Marks: Equatable {
        var leading: Leading?
        var trailing: Trailing?
    }

    /// The pure decision, so a test can call it with a seeded `AppState`.
    @MainActor
    static func marks(for state: AppState) -> Marks {
        let meetings = state.meetings
        let leading = meetings.holdsCapture
            ? Leading(since: meetings.captureStartedAt ?? AppClock.now) : nil
        // Both are cards with a caller suspended behind them, so a dictation does not
        // hide them (`shouldShowAgentAsk` is not touched: the Desk denies an unseen ask
        // after 60 s). The dictation row is what they hide, so the orb moves to their top row.
        let bandHidesRow = state.approvals.pending != nil || state.shouldShowAgentAsk
        let trailing = state.phase == .recording && bandHidesRow
            ? Trailing(label: NotchActivity.listening.label(for: state)) : nil
        return Marks(leading: leading, trailing: trailing)
    }

    let marks: Marks
    /// The width of the black surface, so the marks sit in its wings and not behind the housing.
    let surfaceWidth: CGFloat
    /// The kind of surface. Only the wide bar has the room for the minutes beside the dot.
    let surface: NotchSurfaceWidth
    let geometry: NotchGeometry
    var layout = NotchSurfaceLayout()
    var level: Float = 0
    /// The day item is drawn in this wing beside the dot (the row views start it after the
    /// dot), so the dot has no label.
    var prefixesItem = false

    var body: some View {
        let wing = max(0, (surfaceWidth - geometry.notchWidth) / 2)
        // Three fixed zones: the leading wing, the housing, the trailing wing. Each is a
        // `Color.clear` with the mark laid over it, never the mark itself: a modifier on an
        // empty view draws nothing, and a zone that vanished would shift the other two.
        HStack(spacing: 0) {
            Color.clear
                .frame(width: wing)
                .overlay(alignment: .leading) {
                    if let leading = marks.leading {
                        NotchCaptureMark(since: leading.since, showsLabel: surface == .wide && !prefixesItem)
                            .padding(.leading, Self.leadingInset(surface: surface, layout: layout))
                    }
                }

            Color.clear.frame(width: geometry.notchWidth)

            Color.clear
                .frame(width: wing)
                .overlay(alignment: .trailing) {
                    if let trailing = marks.trailing {
                        HStack(spacing: Theme.Space.sm) {
                            NotchStateChip(label: trailing.label, isListening: true)
                            OrbView(
                                level: level, mode: .listening,
                                diameter: layout.rowOrbDiameter(for: geometry))
                                .frame(
                                    width: layout.rowOrbDiameter(for: geometry),
                                    height: layout.rowOrbDiameter(for: geometry))
                        }
                        .padding(.trailing, NotchTranscriptRow.horizontalPadding)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(trailing.label)
                    }
                }
        }
        .frame(height: layout.rowThickness(for: geometry))
        .allowsHitTesting(false)
    }

    // MARK: - Metrics

    static let dot: CGFloat = 8
    static let dotGap: CGFloat = 6
    /// The click target of the dot, the same square as the x on the bar. The notchless row is 26pt
    /// tall, so there the square runs 1pt past it, above and below.
    static let hitTarget: CGFloat = NotchButton.hitTarget

    /// Where the target starts in the leading wing: centred on the dot, and never left of the surface.
    static func dotTargetLeading(surface: NotchSurfaceWidth, layout: NotchSurfaceLayout) -> CGFloat {
        max(0, leadingInset(surface: surface, layout: layout) + dot / 2 - hitTarget / 2)
    }

    /// Where the leading mark starts in its wing. The resting surface is the `.glyph`
    /// width, a wing of 34pt of which the shape's flare takes 12pt, so the dot is centred
    /// in the wall that is left. Every other surface uses the inset its rows use.
    static func leadingInset(surface: NotchSurfaceWidth, layout: NotchSurfaceLayout) -> CGFloat {
        guard surface == .glyph else { return NotchTranscriptRow.horizontalPadding }
        let flare = NotchShape().topConcaveRadius
        return flare + (layout.glyphSideExtension - flare - dot) / 2
    }

    /// How wide the leading mark is, for the housing test and for sizing.
    static func leadingWidth(showsLabel: Bool) -> CGFloat {
        showsLabel ? dot + dotGap + NotchTextMetrics.width(sizingLabel) : dot
    }

    // MARK: - Words

    /// Every digit is 0, so the wing is measured once and never moves as the minutes change.
    static let sizingLabel = "Rec 00m"

    /// Whole minutes, never seconds.
    static func minutes(since start: Date, now: Date) -> Int {
        max(0, Int(now.timeIntervalSince(start) / 60))
    }

    /// "12m", or "1h 12m" above 59 minutes.
    static func duration(minutes: Int) -> String {
        minutes < 60 ? "\(minutes)m" : String(format: "%dh %02dm", minutes / 60, minutes % 60)
    }

    /// The wing: "Rec 12m", or "1h 12m" above 59 minutes.
    static func wingLabel(minutes: Int) -> String {
        minutes < 60 ? "Rec \(duration(minutes: minutes))" : duration(minutes: minutes)
    }

    /// The hover panel's line and the tray's header.
    static func headline(minutes: Int) -> String {
        "Recording meeting notes \u{00B7} \(duration(minutes: minutes))"
    }

    /// VoiceOver: "Recording meeting notes, 12 minutes".
    static func spoken(minutes: Int) -> String {
        func unit(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        let time = minutes < 60
            ? unit(minutes, "minute")
            : unit(minutes / 60, "hour") + (minutes % 60 == 0 ? "" : " " + unit(minutes % 60, "minute"))
        return "Recording meeting notes, \(time)"
    }
}

/// The dot, and beside it the minutes. The minutes are re-read once a minute from the
/// start, so nothing on the notch counts in seconds.
private struct NotchCaptureMark: View {
    let since: Date
    let showsLabel: Bool

    var body: some View {
        TimelineView(.periodic(from: since, by: 60)) { _ in
            let minutes = NotchCaptureMarks.minutes(since: since, now: AppClock.now)
            HStack(spacing: NotchCaptureMarks.dotGap) {
                // Ember is a live capture. It is never a button fill on the notch.
                Circle()
                    .fill(Theme.Notch.accent)
                    .frame(width: NotchCaptureMarks.dot, height: NotchCaptureMarks.dot)
                if showsLabel {
                    Text(NotchCaptureMarks.wingLabel(minutes: minutes))
                        .font(Typography.notchBody)
                        .foregroundStyle(Theme.Notch.text)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            // A `TimelineView` takes the whole zone and centres its content, so say where it goes.
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(NotchCaptureMarks.spoken(minutes: minutes))
        }
    }
}

/// The dot's click target: a clear 28pt square over the dot. `DictationPillContent` lays it over the
/// surface outside the content's hit test, so it takes its click while the black fill and the rest of
/// the band stay click-through. A click is `AppState.toggleMeetingStop`. It reports its frame in the
/// window (`onFrame`, nil when it goes), so the window takes clicks only while the pointer is on it.
struct NotchMeetingDotTarget: View {
    let surfaceWidth: CGFloat
    let surface: NotchSurfaceWidth
    let geometry: NotchGeometry
    let layout: NotchSurfaceLayout
    var onFrame: (CGRect?) -> Void = { _ in }
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // A clear fill is not hit-tested, so the shape says what the target is.
            Color.clear
                .frame(width: NotchCaptureMarks.hitTarget, height: NotchCaptureMarks.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(GeometryReader { proxy in
            Color.clear
                .onAppear { onFrame(proxy.frame(in: .global)) }
                .onChange(of: proxy.frame(in: .global)) { _, frame in onFrame(frame) }
        })
        .onDisappear { onFrame(nil) }
        .pointerCursor()
        .accessibilityLabel("Meeting notes options")
        .accessibilityHint("Shows Stop and save notes, and Show live notes")
        .padding(.leading, NotchCaptureMarks.dotTargetLeading(surface: surface, layout: layout))
        // The row the marks are drawn in. Only the button is hittable, not this frame.
        .frame(width: surfaceWidth, height: layout.rowThickness(for: geometry), alignment: .leading)
    }
}

/// The hover panel's top line in the Today column. The hover panel is its own window and
/// can open over the wing, so the capture is told here too.
struct NotchCaptureLine: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 60)) { _ in
            let minutes = NotchCaptureMarks.minutes(since: since, now: AppClock.now)
            HStack(spacing: NotchCaptureMarks.dotGap) {
                Circle()
                    .fill(Theme.Notch.accent)
                    .frame(width: NotchCaptureMarks.dot, height: NotchCaptureMarks.dot)
                Text(NotchCaptureMarks.headline(minutes: minutes))
                    .font(Typography.notchBody)
                    .foregroundStyle(Theme.Notch.text)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(NotchCaptureMarks.spoken(minutes: minutes))
        }
    }
}

/// Set by `DictationPillContent` on a row form while the leading mark owns the leading
/// wing. The row views then leave that wing empty and draw their state word as the chip
/// beside the orb, the way they do for the day item.
private struct LeadingWingTakenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var notchLeadingWingTaken: Bool {
        get { self[LeadingWingTakenKey.self] }
        set { self[LeadingWingTakenKey.self] = newValue }
    }
}
