import AppKit
import SwiftUI

/// One meeting, in the main window: the summary, the action items, the person's own notes, the
/// transcript and the recording. It is one column that works from 400 pt to 780 pt.
///
/// **It reads a note and adds no stored field.** `MeetingNoteReader` splits the two stored
/// strings, and every edit is line-exact (`tick`, `replacingOwnNotes`) and goes through
/// `NotesStore.updateNote`, so a pass that lands while the person types keeps what they typed.
/// The title, a tick and the "My notes" block save on their own. Nothing here has a Save button.
struct MeetingNoteView: View {
    let noteID: UUID
    @Bindable var state: AppState
    /// The back control. Nil hides it: only the main window has a list to go back to.
    var onBack: (() -> Void)?
    /// What the headless renderer shows when the Mac has no assistant model.
    private let modelOverride: Bool?

    enum Tab: String, CaseIterable, Identifiable {
        case summary, transcript
        var id: String { rawValue }
        var title: String { self == .summary ? "Summary" : "Transcript" }
    }

    @State private var tab: Tab
    @State private var titleDraft: String
    @State private var ownDraft: String
    @State private var ownCommit: Task<Void, Never>?
    @State private var modelInstalled: Bool
    @State private var copied = false
    @State private var confirmingDelete = false
    @FocusState private var titleFocused: Bool
    @FocusState private var ownFocused: Bool
    @Environment(\.isSnapshot) private var isSnapshot

    init(noteID: UUID, state: AppState, onBack: (() -> Void)? = nil,
         tab: Tab = .summary, modelInstalled: Bool? = nil) {
        self.noteID = noteID
        self.state = state
        self.onBack = onBack
        self.modelOverride = modelInstalled
        let stored = state.notesStore.notes.first { $0.id == noteID }
        _tab = State(initialValue: tab)
        _titleDraft = State(initialValue: stored?.title ?? "")
        _ownDraft = State(initialValue: MeetingNotesGenerator.ownNotesBlock(in: stored?.body ?? ""))
        _modelInstalled = State(initialValue: modelInstalled ?? CleanupModel.General.isInstalled)
    }

    private var note: Note? { state.notesStore.notes.first { $0.id == noteID && !$0.isDeleted } }
    private var controller: MeetingController { state.meetings }

    var body: some View {
        Group {
            if let note {
                content(note, MeetingNoteReader.state(
                    of: note, inFlight: controller.inFlightIDs, modelInstalled: modelInstalled))
            } else {
                missing
            }
        }
        .frame(minWidth: 400, maxWidth: 780, alignment: .leading)
        .onAppear { refreshModel() }
        .onChange(of: state.assistantModelReady) { _, _ in refreshModel() }
        .onDisappear {
            // The recording must not play on once its view is gone: no control is left to stop it.
            state.noteAudioPlayer.stopIfLoaded(noteID)
            ownCommit?.cancel()
            commitOwn()
            commitTitle()
        }
    }

    private func refreshModel() {
        modelInstalled = modelOverride ?? CleanupModel.General.isInstalled
    }

    private func content(_ note: Note, _ readerState: MeetingNoteReader.State) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            header(note, readerState)
            PillPicker(
                items: Tab.allCases.map { .init(value: $0, title: $0.title, label: "\($0.title) tab") },
                selection: $tab, groupLabel: "Meeting sections")
            switch tab {
            case .summary:
                summary(note, readerState)
            case .transcript:
                MeetingTranscriptTab(
                    note: note, player: state.noteAudioPlayer, recordedElsewhere: readerState.recordedElsewhere)
            }
        }
        .confirmationDialog(
            "Delete this meeting note?", isPresented: $confirmingDelete, titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                // Stop first: `deleteNote` removes the file, and the player would keep it open and sounding.
                state.noteAudioPlayer.stopIfLoaded(noteID)
                state.notesStore.deleteNote(noteID)
                onBack?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(NotesSettingsView.deleteMeetingNoteMessage(
                hasLocalRecording: NoteAudioStore.playableURL(for: note) != nil))
        }
    }

    private var missing: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            backButton
            Text("This meeting is no longer in your notes.")
                .font(Typography.body).foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Header

    @ViewBuilder
    private var backButton: some View {
        if let onBack {
            Button(action: onBack) {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left").font(.system(size: 11, weight: .bold))
                    Text("Notes").font(Typography.caption)
                }
            }
            .textButton()
            .accessibilityLabel("Back to Notes")
        }
    }

    private func header(_ note: Note, _ readerState: MeetingNoteReader.State) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            backButton
            titleField
            Text(MeetingNoteText.whenLine(createdAt: note.createdAt, audio: note.audio))
                .font(Typography.subheadline).foregroundStyle(Theme.textSecondary)
            Text(MeetingNoteText.privacyLine(recordedElsewhere: readerState.recordedElsewhere,
                                             syncOn: state.notesSyncEnabled))
                .font(Typography.caption).foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            actions(note, readerState)
        }
    }

    /// The title is saved through `updateNote` on Return and when focus leaves it.
    @ViewBuilder
    private var titleField: some View {
        let font = Typography.title
        Group {
            if isSnapshot {
                Text(titleDraft.isEmpty ? "Meeting" : titleDraft)
                    .font(font).tracking(Typography.titleTracking).foregroundStyle(Theme.textPrimary)
            } else {
                TextField("Meeting title", text: $titleDraft)
                    .textFieldStyle(.plain)
                    .font(font).tracking(Typography.titleTracking).foregroundStyle(Theme.textPrimary)
                    .focused($titleFocused)
                    .onSubmit { commitTitle() }
                    .onChange(of: titleFocused) { _, focused in if !focused { commitTitle() } }
                    .onChange(of: note?.title) { _, stored in
                        if !titleFocused, let stored { titleDraft = stored }
                    }
                    .accessibilityLabel("Meeting title")
                    .iBeamCursor()
            }
        }
        .padding(.bottom, 3)
        .overlay(alignment: .bottom) {
            Rectangle().fill(titleFocused ? Theme.accent : Theme.lineSoft).frame(height: 1)
        }
    }

    private func commitTitle() {
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let note, trimmed != note.title else { return }
        state.notesStore.updateNote(noteID) { $0.title = trimmed }
    }

    // MARK: - Actions

    private func actions(_ note: Note, _ readerState: MeetingNoteReader.State) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                primaryButton(note, readerState)
                if copied {
                    Text("Copied").font(Typography.caption).foregroundStyle(Theme.textTertiary)
                }
                Spacer(minLength: 0)
                moreMenu(note, readerState)
            }
            if let notice = controller.summaryNotice[noteID] {
                Text(notice).font(Typography.caption).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if MeetingNoteText.primaryAction(for: readerState) == .installModel {
                installProgress
            }
        }
    }

    @ViewBuilder
    private func primaryButton(_ note: Note, _ readerState: MeetingNoteReader.State) -> some View {
        switch MeetingNoteText.primaryAction(for: readerState) {
        case .copySummary:
            Button("Copy summary") { copy(MeetingNoteReader.copyText(of: note.body)) }.primaryButton()
        case .writeAgain:
            Button("Write summary again") { controller.rewriteSummary(noteID: noteID) }
                .primaryButton()
                .disabled(!MeetingNoteText.canRewrite(note))
        case .installModel:
            Button("Install the assistant model") { state.assistantModelDownloadRequested = true }
                .primaryButton()
                .disabled(state.assistantModelDownload != nil)
        case nil:
            EmptyView()
        }
    }

    @ViewBuilder
    private var installProgress: some View {
        if let download = state.assistantModelDownload {
            Text("\(download.detail) \(Int(download.fractionCompleted * 100))%")
                .font(Typography.caption).foregroundStyle(Theme.textSecondary)
        } else {
            Text("About 2 GB, once. It stays on this Mac.")
                .font(Typography.caption).foregroundStyle(Theme.textTertiary)
        }
    }

    @ViewBuilder
    private func moreMenu(_ note: Note, _ readerState: MeetingNoteReader.State) -> some View {
        // The dots are one control with one label: VoiceOver says what the menu is for.
        if isSnapshot {
            Image(systemName: "ellipsis").font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.textSecondary).frame(width: 30, height: 30)
        } else {
            Menu {
                Button("Copy transcript") { copy(note.transcript ?? "") }
                    .disabled(note.transcript?.isEmpty != false)
                Button("Copy all as Markdown") { copy(note.body) }
                Button("Show recording in Finder") {
                    if let url = NoteAudioStore.playableURL(for: note) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
                .disabled(NoteAudioStore.playableURL(for: note) == nil)
                if readerState.kind == .written {
                    Button("Write summary again") { controller.rewriteSummary(noteID: noteID) }
                        .disabled(!MeetingNoteText.canRewrite(note))
                }
                Divider()
                Button("Delete meeting", role: .destructive) { confirmingDelete = true }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 14, weight: .semibold))
                    .frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .pointerCursor()
            .accessibilityLabel("More actions for this meeting")
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            copied = false
        }
    }

    // MARK: - Summary tab

    private func summary(_ note: Note, _ readerState: MeetingNoteReader.State) -> some View {
        let sections = MeetingNoteReader.sections(of: note.body)
        let footer = sections.lazy.flatMap(\.lines).first(where: \.isFooter)
        return VStack(alignment: .leading, spacing: 18) {
            if let line = MeetingNoteText.statusLine(
                for: readerState, progress: controller.summaryProgress[noteID]) {
                HStack(spacing: 8) {
                    if readerState.kind == .writing {
                        // `ImageRenderer` cannot draw a spinner, so a render shows a still glyph.
                        if isSnapshot {
                            Image(systemName: "ellipsis.circle").foregroundStyle(Theme.textTertiary)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    Text(line).font(Typography.bodyMedium).foregroundStyle(Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
            }
            ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                if !section.isOwnNotes { sectionView(section, readerState) }
            }
            if let footer {
                Text(footer.text.trimmingCharacters(in: .whitespaces))
                    .font(Typography.caption).foregroundStyle(Theme.textFaint)
            }
            ownNotes
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func sectionView(_ section: MeetingNoteReader.Section, _ readerState: MeetingNoteReader.State) -> some View {
        let lines = section.lines.filter { !$0.isFooter }
        if let heading = section.heading {
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel(heading)
                if section.isActionItems {
                    actionItems(lines)
                } else {
                    sectionText(lines)
                }
            }
        } else {
            lead(lines, readerState)
        }
    }

    /// The text before the first heading: the low-confidence warning, then any notice.
    @ViewBuilder
    private func lead(_ lines: [MeetingNoteReader.Line], _ readerState: MeetingNoteReader.State) -> some View {
        let warning = lines.contains { MeetingNoteText.isWarning($0.text) }
        let rest = lines.filter { !MeetingNoteText.isWarning($0.text) && !MeetingNoteText.isHiddenNotice($0.text, readerState) }
        if warning {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.warning)
                Text(MeetingNotesGenerator.lowConfidenceNotice)
                    .font(Typography.caption).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous).fill(Theme.warningSoft))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Warning: \(MeetingNotesGenerator.lowConfidenceNotice)")
        }
        sectionText(rest)
    }

    @ViewBuilder
    private func sectionText(_ lines: [MeetingNoteReader.Line]) -> some View {
        let text = lines.map(\.text).joined(separator: "\n")
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text(NoteMarkdown.attributed(text))
                .font(Typography.body).foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Only "## Action items" ticks, and it ticks both ways: the same box un-ticks.
    private func actionItems(_ lines: [MeetingNoteReader.Line]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(lines, id: \.index) { line in
                switch NoteMarkdown.classify(line.text) {
                case .blank:
                    EmptyView()
                case .task(let done, let text):
                    HStack(alignment: .top, spacing: 10) {
                        Button { tick(line) } label: {
                            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 17, weight: .regular))
                                .foregroundStyle(done ? Theme.success : Theme.textTertiary)
                                .frame(width: 22, height: 22).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .pointerCursor()
                        .accessibilityLabel(done ? "Mark \(text) as not done" : "Mark \(text) done")
                        .accessibilityValue(done ? "Done" : "Not done")
                        Text(NoteMarkdown.inline(text))
                            .font(Typography.body)
                            .foregroundStyle(done ? Theme.textTertiary : Theme.textPrimary)
                            .strikethrough(done, color: Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                default:
                    Text(NoteMarkdown.attributed(line.text))
                        .font(Typography.body).foregroundStyle(Theme.textPrimary)
                }
            }
        }
    }

    private func tick(_ line: MeetingNoteReader.Line) {
        state.notesStore.updateNote(noteID) {
            $0.body = MeetingNoteReader.tick(body: $0.body, line: line.index, expected: line.text)
        }
    }

    // MARK: - My notes

    private var ownNotes: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("My notes")
            Group {
                if isSnapshot {
                    Text(ownDraft.isEmpty ? "Add your own notes." : ownDraft)
                        .font(Typography.body)
                        .foregroundStyle(ownDraft.isEmpty ? Theme.textFaint : Theme.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 72, alignment: .topLeading)
                } else {
                    TextEditor(text: $ownDraft)
                        .font(Typography.body)
                        .scrollContentBackground(.hidden)
                        .focused($ownFocused)
                        .frame(minHeight: 96)
                        .overlay(alignment: .topLeading) {
                            if ownDraft.isEmpty {
                                Text("Add your own notes.").font(Typography.body)
                                    .foregroundStyle(Theme.textFaint)
                                    .padding(.leading, 5).allowsHitTesting(false)
                            }
                        }
                        .accessibilityLabel("My notes")
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous).fill(Theme.surfaceGlass))
            .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                .strokeBorder(ownFocused ? Theme.accent.opacity(0.5) : Theme.stroke, lineWidth: 1))
        }
        .onChange(of: ownDraft) { _, _ in scheduleOwnCommit() }
        .onChange(of: note.map { MeetingNotesGenerator.ownNotesBlock(in: $0.body) }) { _, stored in
            // A sync or a pass that lands while the person types must not replace their text.
            if let stored, !ownFocused, ownCommit == nil { ownDraft = stored }
        }
    }

    /// Typing saves 0.8 s after the last key, on blur and when the view closes.
    private func scheduleOwnCommit() {
        ownCommit?.cancel()
        ownCommit = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            commitOwn()
            ownCommit = nil
        }
    }

    private func commitOwn() {
        guard let note, ownDraft != MeetingNotesGenerator.ownNotesBlock(in: note.body) else { return }
        let text = ownDraft
        state.notesStore.updateNote(noteID) {
            $0.body = MeetingNoteReader.replacingOwnNotes(body: $0.body, with: text)
        }
    }
}

/// The words, times and choices of the meeting view, as pure functions.
enum MeetingNoteText {
    enum Action: Equatable { case copySummary, writeAgain, installModel }

    /// One primary button per state. A note recorded on another Mac has no transcript here, so it
    /// never offers a write or an install.
    static func primaryAction(for state: MeetingNoteReader.State) -> Action? {
        switch state.kind {
        case .written: return .copySummary
        case .interrupted, .failed, .nothingClear: return state.recordedElsewhere ? nil : .writeAgain
        case .noModel: return state.recordedElsewhere ? nil : .installModel
        case .writing, .tooShort, .noSpeech: return nil
        }
    }

    /// A write needs the stored transcript and enough speech (`MeetingController.rewriteSummary`).
    static func canRewrite(_ note: Note) -> Bool {
        note.transcript.map(MeetingNotesGenerator.hasEnoughSpeech) ?? false
    }

    /// The line above the sections: the writing label, or why the summary is not there.
    static func statusLine(for state: MeetingNoteReader.State, progress: MeetingController.SummaryProgress?) -> String? {
        switch state.kind {
        case .writing:
            if state.recordedElsewhere { return "This summary is being written on the Mac that recorded this meeting." }
            guard let progress else { return "Writing summary" }
            return "Writing summary, \(MeetingNoteReader.progressLabel(index: progress.index, total: progress.total))"
        case .interrupted:
            return "The summary did not finish writing."
        default:
            return nil
        }
    }

    static func isWarning(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces) == MeetingNotesGenerator.lowConfidenceNotice
    }

    /// "Writing notes..." is replaced by the status line while writing or interrupted.
    static func isHiddenNotice(_ line: String, _ state: MeetingNoteReader.State) -> Bool {
        (state.kind == .writing || state.kind == .interrupted)
            && line.trimmingCharacters(in: .whitespaces) == MeetingNotesGenerator.writingNotice
    }

    /// "Thu 3 Dec, 10:02 · 31 min". A note's date is when it was filed, right after the recording
    /// ended, so the start is that minus the recording's length. A note with no recording shows
    /// its filing time and no length.
    // shortcut: the start is derived, so it can be a minute off when mixing was slow. Upgrade when
    // a note stores its start (a data-format decision).
    static func whenLine(createdAt: Date, audio: NoteAudio?, locale: Locale = .current,
                         timeZone: TimeZone = .current) -> String {
        let day = formatter("EEE d MMM", locale, timeZone)
        let time = timeLine(createdAt: createdAt, audio: audio, locale: locale, timeZone: timeZone)
        // The day is the start's day, which is the filing day unless the meeting ran over midnight.
        let start = audio.flatMap { $0.durationMs > 0 ? createdAt.addingTimeInterval(-$0.duration) : nil } ?? createdAt
        return "\(day.string(from: start)), \(time)"
    }

    /// "10:02 · 31 min": the same as `whenLine` without the day, for a row under a day heading.
    static func timeLine(createdAt: Date, audio: NoteAudio?, locale: Locale = .current,
                         timeZone: TimeZone = .current) -> String {
        let time = formatter("jmm", locale, timeZone)
        guard let audio, audio.durationMs > 0 else { return time.string(from: createdAt) }
        return "\(time.string(from: createdAt.addingTimeInterval(-audio.duration))) · \(lengthText(audio.durationMs))"
    }

    private static func formatter(_ template: String, _ locale: Locale, _ timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter
    }

    /// How long a running meeting has gone, in whole minutes ("14 min"), as the live window counts it.
    static func runningLength(since start: Date, now: Date) -> String {
        lengthText(max(0, Int(now.timeIntervalSince(start) / 60)) * 60_000)
    }

    static func lengthText(_ ms: Int) -> String {
        let minutes = Int((Double(ms) / 60_000).rounded())
        if minutes < 1 { return "under 1 min" }
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }

    static func privacyLine(recordedElsewhere: Bool, syncOn: Bool) -> String {
        let where_ = recordedElsewhere ? "on the Mac that recorded this meeting" : "on this Mac"
        let summary = syncOn ? "The written summary syncs to your account." : "The written summary does not sync, because sync is off."
        return "The recording and transcript are \(where_). \(summary)"
    }

    /// "12:31", or "1:02:03" past an hour.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.isFinite ? seconds : 0))
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

/// A row of pills with one selected: the section tabs and the speed. The same look as the
/// Notes page tabs (`NotesSettingsView.tabBar`): a raised selection on a sunken track.
struct PillPicker<Value: Hashable>: View {
    struct Item {
        let value: Value
        let title: String
        let label: String
    }

    let items: [Item]
    @Binding var selection: Value
    let groupLabel: String
    var compact = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                let isSelected = item.value == selection
                Button { selection = item.value } label: {
                    Text(item.title)
                        .font(Typography.sans(compact ? 11.5 : 13, isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Theme.accentText : Theme.textSecondary)
                        .padding(.horizontal, compact ? 9 : 14).padding(.vertical, compact ? 4 : 7)
                        .background {
                            if isSelected {
                                Capsule(style: .continuous).fill(Theme.selection)
                                    .shadow(color: Theme.shadowRaised.color, radius: 6, x: 0, y: 2)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .pointerCursor()
                .accessibilityLabel(item.label)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(3)
        .background(Capsule(style: .continuous).fill(Theme.surfaceSunken.opacity(0.55)))
        .overlay(Capsule(style: .continuous).strokeBorder(Theme.lineSoft, lineWidth: 1))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(groupLabel)
    }
}
