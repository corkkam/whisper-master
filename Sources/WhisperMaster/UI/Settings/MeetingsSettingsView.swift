import SwiftUI

/// The **Meetings** page: the note taker's home. A state card at the top starts or stops notes,
/// and every earlier meeting is listed under it in day groups. The offer switch is below the list.
///
/// Every start goes through `MeetingController.requestNotes`. The App layer wires that to the
/// tray's gated start (sign-in, then setup's capture gate), so this page never calls
/// `takeNotes()` itself and cannot record past the gate.
///
/// A meeting note is an ordinary `Note`. It has no stored "is a meeting" field, because a new
/// stored field is a data-format change (see `Note`). The list uses `MeetingNoteReader.isMeetingNote`,
/// a heuristic, and `MeetingListModel` for everything a row says. A row sets
/// `AppState.requestedMeetingID`, and `SettingsView` opens the meeting.
struct MeetingsSettingsView: View {
    @Bindable var state: AppState
    /// What the headless renderer shows when the Mac has no assistant model.
    private let modelOverride: Bool?

    @State private var query: String
    /// `query` after the debounce. The list filters on this one.
    @State private var appliedQuery: String
    @State private var modelInstalled: Bool
    @Environment(\.isSnapshot) private var isSnapshot

    static let privacyCaption = "The recording and the transcript stay on this Mac. The written notes sync to your account like your other notes."
    static let intro = [
        "Press the button when a call or talk starts.",
        "The words are written down on this Mac while people talk.",
        "When you stop, the summary and the action items are filed here.",
    ]

    init(state: AppState, query: String = "", modelInstalled: Bool? = nil) {
        self.state = state
        self.modelOverride = modelInstalled
        _query = State(initialValue: query)
        _appliedQuery = State(initialValue: query)
        _modelInstalled = State(initialValue: modelInstalled ?? CleanupModel.General.isInstalled)
    }

    private var meetings: MeetingController { state.meetings }

    var body: some View {
        let all = MeetingListModel.meetings(in: state.notesStore.notes)
        VStack(alignment: .leading, spacing: 26) {
            stateCard(hasMeetings: !all.isEmpty)
            if !all.isEmpty { list(all) }
            SectionLabel("Offers")
            offers
        }
        .onAppear { modelInstalled = modelOverride ?? CleanupModel.General.isInstalled }
        .onChange(of: state.assistantModelReady) { _, _ in
            modelInstalled = modelOverride ?? CleanupModel.General.isInstalled
        }
        // A key restarts the wait. Clearing the field applies at once.
        .task(id: query) {
            guard query != appliedQuery else { return }
            if !query.isEmpty { try? await Task.sleep(for: MeetingListModel.searchDebounce) }
            if !Task.isCancelled { appliedQuery = query }
        }
    }

    // MARK: - The state card

    @ViewBuilder
    private func stateCard(hasMeetings: Bool) -> some View {
        if let session = meetings.session {
            recordingCard(session)
        } else if !hasMeetings && !meetings.isWritingNotes {
            emptyCard
        } else {
            idleCard
        }
    }

    private func recordingCard(_ session: MeetingSession) -> some View {
        let title = session.call.calendarTitle ?? session.call.name
        return SettingsCard {
            HStack(spacing: Theme.Space.md) {
                HStack(spacing: Theme.Space.md) {
                    RecordDot(isLive: true, size: 8)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(Typography.headline).tracking(Typography.headlineTracking)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        TimelineView(.periodic(from: .now, by: 20)) { context in
                            Text(MeetingNoteText.runningLength(since: session.startedAt, now: context.date))
                                .font(Typography.subheadline)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: Theme.Space.md)
                HStack(spacing: 10) {
                    Button("Stop") { meetings.stopNotes() }
                        .outlinedButton()
                    Button("Show meeting notes") { meetings.showLiveWindow() }
                        .primaryButton()
                }
                // Without this the labels wrap to two lines.
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.vertical, 17)
            // Without the assistant model the notes pass is skipped (`MeetingController.stopNotes`).
            if !modelInstalled {
                note("The transcript and recording are saved when you stop. Install the assistant model in Settings to get written notes.")
            }
            errorLine
        }
    }

    /// Not recording, and at least one meeting is listed (or one is being written).
    private var idleCard: some View {
        SettingsCard {
            SettingsRow(meetings.isWritingNotes ? "Writing notes" : "Not recording",
                        subtitle: meetings.isWritingNotes
                            ? "The notes will be in the list when they are done."
                            : "Take notes for any call or talk. Nothing is recorded until you press the button.") {
                startButton
            }
            errorLine
        }
    }

    /// No meeting yet: what will happen, the privacy line and the one button.
    private var emptyCard: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Notes for any call or talk")
                    .font(Typography.headline).tracking(Typography.headlineTracking)
                    .foregroundStyle(Theme.textPrimary)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Self.intro, id: \.self) { line in
                        Text(line).font(Typography.subheadline).foregroundStyle(Theme.textSecondary)
                    }
                }
                Text(Self.privacyCaption)
                    .font(Typography.caption).foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                startButton
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 20)
            errorLine
        }
    }

    private var startButton: some View {
        Button("Take meeting notes") { meetings.requestNotes() }
            .primaryButton()
            // Without this the label wraps to two lines beside a long subtitle.
            .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var errorLine: some View {
        if let error = meetings.lastError { note(error, color: Theme.danger) }
    }

    private func note(_ text: String, color: Color = Theme.textSecondary) -> some View {
        Text(text)
            .font(Typography.caption)
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 14)
    }

    // MARK: - The list

    private func list(_ all: [Note]) -> some View {
        let shown = all.filter { MeetingListModel.matches($0, query: appliedQuery) }
        let groups = MeetingListModel.groups(
            of: shown, inFlight: meetings.inFlightIDs, modelInstalled: modelInstalled)
        return VStack(alignment: .leading, spacing: 22) {
            searchField
            if groups.isEmpty {
                Text("No meeting has \u{201C}\(appliedQuery)\u{201D} in its title, notes or transcript.")
                    .font(Typography.subheadline).foregroundStyle(Theme.textSecondary)
            }
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: 10) {
                    SectionLabel(group.title)
                    SettingsCard {
                        ForEach(Array(group.rows.enumerated()), id: \.element.id) { index, row in
                            if index > 0 { RowDivider() }
                            rowButton(row)
                        }
                    }
                }
            }
            if !groups.isEmpty {
                Text(Self.privacyCaption)
                    .font(Typography.caption).foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: "magnifyingglass")
                .font(Typography.caption).foregroundStyle(Theme.textTertiary)
                .accessibilityHidden(true)
            // `ImageRenderer` cannot draw a `TextField`, so a render shows its text.
            if isSnapshot {
                Text(query.isEmpty ? "Search meetings" : query)
                    .font(Typography.subheadline)
                    .foregroundStyle(query.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                Spacer(minLength: 0)
            } else {
                TextField("Search meetings", text: $query)
                    .textFieldStyle(.plain)
                    .font(Typography.subheadline).foregroundStyle(Theme.textPrimary)
                    .accessibilityLabel("Search meetings")
                    .iBeamCursor()
            }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .iconButton(size: 22, tooltip: "Clear search")
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, 7)
        .background(Capsule(style: .continuous).fill(Theme.surface))
        .overlay(Capsule(style: .continuous).strokeBorder(Theme.strokeStrong, lineWidth: 1))
    }

    private func rowButton(_ row: MeetingListModel.Row) -> some View {
        Button { state.requestedMeetingID = row.id } label: {
            // The summary line runs under the chips, so a chip never squeezes it.
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .top, spacing: Theme.Space.md) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.title)
                            .font(Typography.bodyMedium).foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        Text(row.when)
                            .font(Typography.caption).foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: Theme.Space.sm)
                    HStack(spacing: Theme.Space.sm) {
                        if let todo = row.todo { Chip(todo).fixedSize() }
                        if let chip = row.stateChip { StatusPill(text: chip) }
                    }
                    Image(systemName: "chevron.right")
                        .font(Typography.caption).foregroundStyle(Theme.textFaint)
                        .padding(.top, 3)
                        .accessibilityHidden(true)
                }
                if let line = row.summaryLine {
                    Text(NoteMarkdown.inline(line))
                        .font(Typography.subheadline).foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .accessibilityLabel([row.title, row.when, row.stateChip, row.todo, row.summaryLine]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint("Opens the meeting")
    }

    // MARK: - Offers

    private var offers: some View {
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
    }
}
