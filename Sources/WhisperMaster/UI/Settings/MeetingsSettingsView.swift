import SwiftUI

/// The **Meetings** page: the note taker's home. A person starts or stops notes
/// here, chooses whether the notch offers them, and reaches the notes that earlier
/// meetings filed.
///
/// Every start goes through `MeetingController.requestNotes`. The App layer wires
/// that to the tray's gated start (sign-in, then setup's capture gate), so this
/// page never calls `takeNotes()` itself and cannot record past the gate.
///
/// A meeting note is an ordinary `Note`. It has no stored "is a meeting" field,
/// because a new stored field is a data-format change (see `Note`). The list of
/// earlier meetings uses `isMeetingNote`, a heuristic.
struct MeetingsSettingsView: View {
    @Bindable var state: AppState
    /// Opens Notes & Reminders on its Notes tab.
    var openNotes: () -> Void = {}

    /// How many earlier meeting notes the page lists.
    private static let recentLimit = 3

    private var meetings: MeetingController { state.meetings }

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            SectionLabel("Take notes")
            VStack(alignment: .leading, spacing: 10) {
                SettingsCard {
                    controlRow
                    if let error = meetings.lastError {
                        Text(error)
                            .font(Typography.caption)
                            .foregroundStyle(Theme.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 14)
                    }
                }
                Text("The recording and the transcript stay on this Mac. The written notes sync to your account like your other notes.")
                    .font(Typography.caption)
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SectionLabel("Offers")
            SettingsCard {
                SettingsRow("Offer to take meeting notes",
                            subtitle: "When a Slack huddle, Teams, Zoom or Meet call starts, the notch asks if you want notes. Nothing is recorded until you say yes.") {
                    ThemeToggle(isOn: $state.meetingDetectionEnabled, label: "Offer to take meeting notes")
                }
                if !state.meetingIgnoredApps.isEmpty {
                    HStack(spacing: 8) {
                        Text("Never offered for \(state.meetingIgnoredApps.count) app\(state.meetingIgnoredApps.count == 1 ? "" : "s").")
                            .font(Typography.caption)
                            .foregroundStyle(Theme.textSecondary)
                        Spacer(minLength: 8)
                        SecondaryButton(title: "Reset") { state.meetingIgnoredApps = [] }
                    }
                    .padding(.bottom, 14)
                }
            }

            SectionLabel("Earlier meetings")
            SettingsCard { earlierMeetings }
        }
    }

    // MARK: - Start and stop

    /// The page's one primary control. The label and the action follow the recording.
    private var controlRow: some View {
        SettingsRow(statusTitle, subtitle: statusSubtitle) {
            HStack(spacing: 10) {
                if meetings.isRecording {
                    Button("Show live notes") { meetings.showLiveWindow() }
                        .outlinedButton()
                }
                Button(meetings.isRecording ? "Stop meeting notes" : "Take meeting notes") {
                    if meetings.isRecording {
                        meetings.stopNotes()
                    } else {
                        meetings.requestNotes()
                    }
                }
                .primaryButton()
            }
            // Without this the Stop label wraps to two lines beside "Show live notes".
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var statusTitle: String {
        if meetings.isRecording { return "Recording a meeting" }
        return meetings.isWritingNotes ? "Writing notes" : "Not recording"
    }

    private var statusSubtitle: String {
        if let session = meetings.session {
            // Without the assistant model the notes pass is skipped (`MeetingController.stopNotes`).
            let after = CleanupModel.General.isInstalled
                ? "The notes are written after you stop."
                : "The transcript and recording are saved when you stop. Install the assistant model in Settings to get written notes."
            return "\(session.call.calendarTitle ?? session.call.name). Stop when the call ends. \(after)"
        }
        if meetings.isWritingNotes { return "The notes will be in Notes when they are done." }
        return "Take notes for any call or talk. Nothing is recorded until you press the button."
    }

    // MARK: - Earlier meetings

    @ViewBuilder
    private var earlierMeetings: some View {
        let recent = recentNotes
        ForEach(recent) { note in
            HStack(spacing: 12) {
                Text(note.title.isEmpty ? "Meeting" : note.title)
                    .font(Typography.sans(13.5, .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(note.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                    .font(Typography.caption)
                    .foregroundStyle(Theme.textTertiary)
            }
            .padding(.vertical, 12)
            RowDivider()
        }
        SettingsRow(recent.isEmpty ? "No meeting notes recorded on this Mac" : "All your notes",
                    subtitle: "Each meeting is filed as a note in Notes & Reminders, with its transcript and recording.") {
            SecondaryButton(title: "Open Notes", action: openNotes)
        }
    }

    private var recentNotes: [Note] {
        Array(state.notesStore.visibleNotes
            .filter(Self.isMeetingNote)
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(Self.recentLimit))
    }

    /// A meeting's recording is mixed into `<noteID>.m4a` (`MeetingAudioRecorder.finish`).
    /// A dictated note's recording is a `.wav` (`NoteAudioStore.save`).
    // shortcut: a meeting whose recording failed to mix has no .m4a, and a meeting note
    // synced from another Mac has no audio at all (`NoteWire` does not sync it), so
    // neither is listed. Upgrade when `Note` may carry a stored kind (a data-format decision).
    nonisolated static func isMeetingNote(_ note: Note) -> Bool {
        note.audio?.fileName.hasSuffix(".m4a") == true
    }
}
