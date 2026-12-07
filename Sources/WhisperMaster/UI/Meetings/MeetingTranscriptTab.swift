import SwiftUI

/// The transcript tab of `MeetingNoteView`: a sticky player row, then the turns as lazy rows.
///
/// A row shows its stored time and no second clock. The time is when the words landed, 11 to 25 s
/// after they were said (`MeetingNoteReader.seekLead`). A long turn is split for display
/// (`MeetingNoteReader.displayRows`), so one 50,000-character turn is many small rows, not one
/// `Text` that hangs the view. On a Mac that did not record the meeting there is nothing to show
/// but one sentence.
struct MeetingTranscriptTab: View {
    let note: Note
    let player: NoteAudioPlayer
    let recordedElsewhere: Bool

    @State private var cache = RowCache()
    @Environment(\.isSnapshot) private var isSnapshot

    struct Row: Identifiable, Equatable {
        let id: String
        let turn: MeetingNoteReader.Turn
        let text: String
        /// Only the first row of a turn carries the speaker and the time.
        let showsHeader: Bool
    }

    /// Rows are built once per transcript, not once per frame. A reference type, so filling it
    /// during `body` publishes nothing.
    final class RowCache {
        var transcript: String?
        var rows: [Row] = []
    }

    static func rows(for transcript: String) -> [Row] {
        MeetingNoteReader.turns(of: transcript).flatMap { turn in
            MeetingNoteReader.displayRows(of: turn).enumerated().map { offset, text in
                Row(id: "\(turn.index)-\(offset)", turn: turn, text: text, showsHeader: offset == 0)
            }
        }
    }

    private func rows() -> [Row] {
        let transcript = note.transcript ?? ""
        if cache.transcript != transcript {
            cache.rows = Self.rows(for: transcript)
            cache.transcript = transcript
        }
        return cache.rows
    }

    private var hasRecording: Bool { note.audio != nil && (isSnapshot || NoteAudioStore.playableURL(for: note) != nil) }

    var body: some View {
        if recordedElsewhere {
            message("The transcript and recording are on the Mac that recorded this meeting.")
        } else {
            let rows = rows()
            if rows.isEmpty && !hasRecording {
                message("No transcript was saved for this meeting.")
            } else {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        if note.audio != nil && !hasRecording {
                            message("The recording is no longer on this Mac.").padding(.bottom, 8)
                        }
                        if rows.isEmpty {
                            message("No transcript was saved for this meeting.")
                        }
                        ForEach(rows) { row in
                            TurnRow(row: row, note: note, player: player, hasRecording: hasRecording)
                        }
                    } header: {
                        if hasRecording { PlayerRow(note: note, player: player) }
                    }
                }
            }
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).font(Typography.body).foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TurnRow: View {
    let row: MeetingTranscriptTab.Row
    let note: Note
    let player: NoteAudioPlayer
    let hasRecording: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if row.showsHeader, let speaker = row.turn.speaker { header(speaker) }
            Text(row.text)
                .font(Typography.body).foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }

    private func header(_ speaker: MeetingSpeaker) -> some View {
        HStack(spacing: 8) {
            Text(speaker.label)
                .font(Typography.label)
                .foregroundStyle(speaker == .me ? Theme.accent : Theme.textSecondary)
            if let seconds = row.turn.seconds { time(seconds) }
        }
    }

    @ViewBuilder
    private func time(_ seconds: Int) -> some View {
        let text = MeetingNoteText.clock(TimeInterval(seconds))
        let duration = note.audio?.duration ?? 0
        if MeetingNoteReader.timeClickSeeks, hasRecording,
           let target = MeetingNoteReader.seekTime(for: row.turn, duration: duration) {
            Button { player.play(note, from: target) } label: {
                Text(text).font(Typography.caption).monospacedDigit().foregroundStyle(Theme.textTertiary)
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .accessibilityLabel("Play from \(text)")
        } else {
            Text(text).font(Typography.caption).monospacedDigit().foregroundStyle(Theme.textTertiary)
        }
    }
}

/// Play, the scrubber, "12:31 / 31:00" and the speed. It is the section header of the lazy list,
/// so it stays at the top while the rows scroll. The position is read from the player inside a
/// `TimelineView`, so nothing publishes while the recording is paused.
private struct PlayerRow: View {
    let note: Note
    let player: NoteAudioPlayer
    @State private var scrubbing: Double?

    /// The loaded file's length, or the stored one before anything is loaded.
    private var total: TimeInterval {
        let loaded = player.length(of: note.id)
        return loaded > 0 ? loaded : note.audio?.duration ?? 0
    }

    private var speeds: [PillPicker<Float>.Item] {
        [(1, "1x"), (1.5, "1.5x"), (2, "2x")].map { .init(value: $0.0, title: $0.1, label: "Playback speed \($0.1)") }
    }

    var body: some View {
        let playing = player.isPlaying(note.id)
        HStack(spacing: 10) {
            Button { player.togglePause(note) } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 12, weight: .bold))
            }
            .iconButton(tooltip: playing ? "Pause" : "Play the recording")
            .accessibilityLabel(playing ? "Pause the recording" : "Play the recording")

            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let total = self.total
                let position = scrubbing.map { $0 * total } ?? player.position(of: note.id)
                HStack(spacing: 10) {
                    ScrubBar(
                        fraction: total > 0 ? min(max(position / total, 0), 1) : 0,
                        spoken: "\(MeetingNoteText.clock(position)) of \(MeetingNoteText.clock(total))",
                        onDrag: { scrubbing = $0 },
                        onEnd: { fraction in
                            player.seek(note, to: fraction * total)
                            scrubbing = nil
                        },
                        onStep: { player.seek(note, to: position + $0) })
                    Text("\(MeetingNoteText.clock(position)) / \(MeetingNoteText.clock(total))")
                        .font(Typography.caption).monospacedDigit()
                        .foregroundStyle(Theme.textSecondary).fixedSize()
                        .accessibilityHidden(true)
                }
            }

            PillPicker(
                items: speeds,
                selection: Binding(get: { player.rate }, set: { player.setRate($0) }),
                groupLabel: "Playback speed", compact: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .glassCard(radius: Theme.controlRadius)
        .padding(.bottom, 6)
    }
}

/// The scrubber: a track, the played part and a thumb, drawn here because `Slider` is an AppKit
/// control that `ImageRenderer` cannot draw. VoiceOver adjusts it in 10 s steps.
private struct ScrubBar: View {
    let fraction: Double
    let spoken: String
    let onDrag: (Double) -> Void
    let onEnd: (Double) -> Void
    let onStep: (TimeInterval) -> Void

    private static let step: TimeInterval = 10

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.surfaceSunken).frame(height: 4)
                Capsule().fill(Theme.accent).frame(width: width * fraction, height: 4)
                Circle().fill(Theme.accent).frame(width: 12, height: 12)
                    .offset(x: min(max(width * fraction - 6, 0), width - 12))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { onDrag(Self.fraction(at: $0.location.x, width: width)) }
                    .onEnded { onEnd(Self.fraction(at: $0.location.x, width: width)) })
        }
        .frame(minWidth: 60, maxWidth: .infinity)
        .frame(height: 22)
        .pointerCursor()
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue(spoken)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onStep(Self.step)
            case .decrement: onStep(-Self.step)
            @unknown default: break
            }
        }
    }

    static func fraction(at x: CGFloat, width: CGFloat) -> Double {
        Double(min(max(x / width, 0), 1))
    }
}
