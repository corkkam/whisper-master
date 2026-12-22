import AppKit
import SwiftUI

/// True while rendering design snapshots. Production code leaves this false; the
/// two AppKit-backed controls (the hotkey `Menu` and the vocabulary `TextEditor`)
/// substitute a static SwiftUI stand-in when it's set, since `ImageRenderer`
/// can't draw AppKit controls.
private struct SnapshotEnvironmentKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var isSnapshot: Bool {
        get { self[SnapshotEnvironmentKey.self] }
        set { self[SnapshotEnvironmentKey.self] = newValue }
    }
}

#if DEBUG
/// Renders the app's SwiftUI surfaces to PNG files using `ImageRenderer`, with
/// no window or screen access — used to iterate on the design headlessly.
/// Triggered via the `WM_SNAPSHOT=<dir>` environment variable (see AppMain).
/// DEBUG-only design tooling; compiled out of shipping Release builds.
@MainActor
enum SnapshotMode {
    static func run(outputDirectory: String) {
        let dir = URL(fileURLWithPath: outputDirectory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let viewModel = DictationViewModel()
        seedMockData(viewModel.state)
        let state = viewModel.state
        // The Coding panel below is the console's stacked layout, so it has a Crew to show.
        seedCrewConsole(state, .idle)

        // Full window (top-tab masthead + body). The detail ScrollView may
        // collapse in ImageRenderer, so the per-section panels below carry the body.
        for section in [SettingsSection.settings, .traces, .engine] {
            render(
                SettingsView(viewModel: viewModel, state: state, initialSection: section)
                    .frame(width: 900, height: 700),
                to: dir.appendingPathComponent("window-\(section.rawValue).png")
            )
        }

        // The Dictation card with the Globe-key tap holding the key, and not.
        renderRecordingTap(dir, viewModel: viewModel)

        // Notes gets its own full-window render, wider than the rest: it's the only
        // section with an expandable sidebar group, and the only way to check that the
        // group's sub-rows read as subordinate to their parent is to see them beside
        // the other five nav items. 900pt would also squeeze the canvas into one
        // column and hide the layout being checked.
        render(
            SettingsView(viewModel: viewModel, state: state, initialSection: .notes)
                .frame(width: 1320, height: 820),
            to: dir.appendingPathComponent("window-notes.png")
        )

        // Each section's panel on its own (ImageRenderer collapses flexible
        // ScrollViews, so we render the fixed detail container instead).
        for section in SettingsSection.allCases {
            render(
                detailContainer(section: section, viewModel: viewModel, state: state),
                to: dir.appendingPathComponent("panel-\(section.rawValue).png")
            )
        }

        // Notes & Reminders is three surfaces behind one section — the split
        // overview, the sticky canvas, and the reminders list — so the one
        // `panel-notes` render above only covers a third of it.
        for tab in NotesTab.allCases {
            render(
                detailContainer(section: .notes, viewModel: viewModel, state: state, notesTab: tab),
                to: dir.appendingPathComponent("panel-notes-\(tab.rawValue).png")
            )
        }

        // Traces is two tabs, and its whole content is in the *expanded* row — the
        // stage chain, the rejected rewrite, the decision ladder, the tool calls. The
        // `panel-traces` render above shows two collapsed rows and none of that, so
        // each tab gets a render with its first row open.
        for (tab, open) in [
            // The rejected-polish row, which is the dictation tab's whole reason to
            // exist; and *both* assistant rows, since the calls block only appears on
            // the one that actually reached a connector.
            (TraceTab.dictation, Set(state.traces.dictation.dropFirst().map(\.id))),
            (TraceTab.assistant, Set(state.traces.assistant.map(\.id))),
        ] {
            render(
                tracesContainer(state: state, viewModel: viewModel, tab: tab, expanded: open),
                to: dir.appendingPathComponent("panel-traces-\(tab.rawValue)-open.png")
            )
        }

        // The Model Lab is two tabs behind one section, and the `panel-lab`
        // render above only ever shows the first. The leaderboard is where the
        // memory trace and the ranked table live, so it gets its own pass.
        state.lab.tab = .leaderboard
        render(
            detailContainer(section: .lab, viewModel: viewModel, state: state),
            to: dir.appendingPathComponent("panel-lab-leaderboard.png"))

        // The Arena tab needs a field, not a pair, so it gets its own four-model
        // run. Then the vote sheet, after one vote, so the line that names the
        // last pair is in the render. All in memory (`seedForSnapshot`).
        state.lab.seedForSnapshot(
            runs: [mockArenaRun()],
            installedIDs: ["s1-mini-4bit", "qwen3-1.7b-4bit", "qwen3-4b-instruct-2507-4bit"])
        state.lab.tab = .arena
        state.lab.arenaSelectedID = "qwen3-1.7b-4bit"
        render(
            detailContainer(section: .lab, viewModel: viewModel, state: state),
            to: dir.appendingPathComponent("panel-lab-arena.png"))
        if let duel = state.lab.arenaBoard?.duels.first {
            state.lab.vote(duel, pick: .left)
        }
        render(LabArenaVoteSheet(lab: state.lab), to: dir.appendingPathComponent("panel-lab-arena-vote.png"))
        state.lab.seedForSnapshot(
            runs: [mockLabRun()],
            installedIDs: ["s1-mini-4bit", "qwen3-1.7b-4bit", "qwen3-4b-instruct-2507-4bit"])
        state.lab.tab = .compare

        // The account popup that hangs off the sidebar profile row (it replaced
        // the Account page, so it has no section panel of its own). Rendered
        // twice: the ordinary "Check for updates" button, and the state it takes
        // once Sparkle has found something — the two are one control and the
        // whole point of the second render is that they stay a pair.
        for (name, version) in [("panel-account-popover", String?.none),
                                ("panel-account-popover-update", "1.2.0")] {
            let accountPopover = AccountPopoverCard(
                displayName: "Alex Rivera",
                email: "alex@whispermaster.app",
                accountID: "user_2aBcDeFgHiJkLmN",
                memberSince: "Joined June 2026",
                imageURL: nil,
                signOut: {},
                updateVersion: version
            )
            .background(Theme.surface)
            .padding(20)
            .background(Color(white: 0.9))
            render(accountPopover, to: dir.appendingPathComponent("\(name).png"))
        }

        renderSignedOut(dir, viewModel: viewModel)
        renderAgentEndpoint(dir)
        renderConnectedTool(dir)
        renderAgentFaces(dir)
        renderCrewConsole(dir, viewModel: viewModel)

        // Onboarding, in the notch — one render per beat, plus the two states
        // inside the microphone beat that the orb is doing the work in.
        let engine: @MainActor () -> EngineStatus = { EngineStatus(state) }
        renderOnboarding(dir, name: "onboarding-1-microphone", state: state) {
            .snapshot(step: .microphone)
        }
        renderOnboarding(dir, name: "onboarding-1b-mic-listening", state: state) {
            .snapshot(step: .microphone, micGranted: true, micCheckRunning: true, level: 0.34)
        }
        renderOnboarding(dir, name: "onboarding-1c-mic-heard", state: state) {
            .snapshot(step: .microphone, micGranted: true, heardVoice: true, level: 0.5)
        }
        renderOnboarding(dir, name: "onboarding-2-accessibility", state: state) {
            .snapshot(step: .accessibility, micGranted: true)
        }
        renderOnboarding(dir, name: "onboarding-3-open-at-login", state: state) {
            .snapshot(step: .openAtLogin, micGranted: true, accessibilityGranted: true)
        }
        // The state that looks enabled and isn't: registered, held by macOS until
        // the user approves it under Login Items.
        renderOnboarding(dir, name: "onboarding-3b-login-needs-approval", state: state) {
            .snapshot(
                step: .openAtLogin,
                micGranted: true,
                accessibilityGranted: true,
                launchAtLoginNeedsApproval: true)
        }
        renderOnboarding(dir, name: "onboarding-4-ready", state: state) {
            .snapshot(
                step: .ready,
                micGranted: true,
                accessibilityGranted: true,
                launchAtLoginEnabled: true,
                engineStatus: engine)
        }
        // The finished form of the last beat: engine ready, so the sub-line hands
        // off to the assistant chord instead of reporting download progress.
        let engineBefore = state.preparedEngine
        state.preparedEngine = state.selectedEngine
        renderOnboarding(dir, name: "onboarding-4b-ready-engine-done", state: state) {
            .snapshot(
                step: .ready,
                micGranted: true,
                accessibilityGranted: true,
                launchAtLoginEnabled: true,
                engineStatus: engine)
        }
        state.preparedEngine = engineBefore
        renderOnboardingCues(dir, state: state)
        renderOnboardingKeyCues(dir, state: state)

        // The hover quick-actions band: what the notch holds when the pointer rests
        // on it. Both states, since the empty one is what a fresh account sees.
        //
        // It reads a state of its own, seeded with the clock pinned at `snapshotNow`.
        // `state` above is seeded from the real clock, which is right for the settings
        // pages (their views read it) and wrong here: it would put the time of the run
        // on the band.
        AppClock.pinned = snapshotNow
        let notchState = AppState()
        seedMockData(notchState)
        AppClock.pinned = nil
        renderQuickActions(dir, name: "quick-actions", state: notchState)
        renderQuickActions(dir, name: "quick-actions-empty", state: AppState())
        // One render per tab: the pinned connections (seeded below) each have one.
        renderQuickActions(dir, name: "quick-actions-notes", state: notchState, tab: .notes)
        renderQuickActions(dir, name: "quick-actions-settings", state: notchState, tab: .settings)
        for (index, pinned) in notchState.connectorStore.pinnedToNotch.enumerated() {
            renderQuickActions(dir, name: "quick-actions-pin-\(index + 1)", state: notchState,
                               tab: .connector(pinned.id))
        }

        // Notch pill / moment-of-truth states. The dark surface is rendered on a
        // neutral backdrop so the black band reads. Each state uses its own fresh
        // AppState so the fields don't bleed across renders.
        // Recording — the menu-bar row, with the state in words at the leading edge
        // and the orb at the trailing one.
        renderPill(dir, name: "pill-0-listening-empty") { s in
            s.phase = .recording
            s.audioLevel = 0.18
        }
        // Latched by a double-tap — "Dictating (hands-free)" is the longest state
        // word there is, and `wideSideExtension` is sized to it. If this one ever
        // renders truncated or runs under the camera housing, the wing is too short.
        // Set via `handsFreeActive` (transient) rather than `holdToTalkEnabled`,
        // which persists — a headless render must not rewrite the user's settings.
        renderPill(dir, name: "pill-0b-listening-hands-free") { s in
            s.phase = .recording
            s.handsFreeActive = true
            s.audioLevel = 0.3
        }
        // The same row *with words streaming in*, which must look identical to the
        // one above: the band never shows the live transcript. This render is the
        // regression check on that, so don't "fix" it by expecting a wide band.
        renderPill(dir, name: "pill-1-listening-transcript-hidden") { s in
            s.phase = .recording
            s.audioLevel = 0.42
            s.transcript.latestConfirmed = "let's ship the notch transcript today and"
            s.transcript.latestPartial = "see how it reads"
        }
        renderPill(dir, name: "pill-2-finalizing") { s in
            s.phase = .stopping
            s.transcript.latestConfirmed = "let's ship the notch transcript today"
        }
        renderPill(dir, name: "pill-3-delivered") { s in
            s.phase = .idle
            s.deliveredAt = snapshotNow
        }
        // The Ready notice: setup closed before the speech files were ready, and
        // now they are. The lowest banner rung, one line, typing on and off.
        renderPill(dir, name: "pill-13-ready-notice") { s in
            s.phase = .idle
            s.readyNoticeAt = snapshotNow
        }
        renderPill(dir, name: "pill-13b-ready-notice-typing-off") { s in
            s.phase = .idle
            s.readyNoticeAt = snapshotNow
            s.readyNoticeTypingOn = false
        }
        // The assistant chord (or the agent key) pressed with no account: the sign-in
        // prompt, and the same band once the words were held instead of typed.
        renderPill(dir, name: "pill-15-sign-in-prompt") { s in
            s.phase = .idle
            s.commandConfirmation = "Sign in to use the assistant"
            s.commandConfirmationDetail = "Tap to sign in. Dictation works without an account."
            s.commandConfirmationIcon = "person.crop.circle.badge.exclamationmark"
            s.commandConfirmationAt = snapshotNow
        }
        renderPill(dir, name: "pill-15b-sign-in-prompt-words-held") { s in
            s.phase = .idle
            s.commandConfirmation = "Sign in to use the assistant"
            s.commandConfirmationDetail = "Your words are copied. Tap to sign in."
            s.commandConfirmationIcon = "person.crop.circle.badge.exclamationmark"
            s.commandConfirmationAt = snapshotNow
        }
        // A hold let go before the recording began: the one line that says nothing
        // was recorded. No second line, no chime.
        renderPill(dir, name: "pill-16-not-started") { s in
            s.phase = .idle
            s.commandConfirmation = "Not started"
            s.commandConfirmationDetail = ""
            s.commandConfirmationIcon = "mic.slash"
            s.commandConfirmationAt = snapshotNow
        }
        // The microphone is off for this app: the band names the cause and a tap opens
        // the Privacy pane. Not the red failure line. No chime.
        renderPill(dir, name: "pill-17-mic-access-off") { s in
            s.phase = .idle
            s.commandConfirmation = "Microphone access is off"
            s.commandConfirmationDetail = "Tap to open Settings"
            s.commandConfirmationIcon = "mic.slash"
            s.commandConfirmationTarget = .microphoneSettings
            s.commandConfirmationAt = snapshotNow
        }
        // The microphone has sent only silence for two seconds: the state word names the
        // device (cut to 18 characters) in place of "Dictating".
        renderPill(dir, name: "pill-17b-no-sound-row") { s in
            s.phase = .recording
            s.audioLevel = 0
            s.silentInputName = "MacBook Pro Microphone"
        }
        // …and the band after a hold that ended with no words, on a microphone that
        // never sent sound: it opens the Sound pane.
        renderPill(dir, name: "pill-17c-no-sound-end") { s in
            s.phase = .idle
            s.commandConfirmation = SilenceWatch.headline(forInputNamed: "MacBook Pro Microphone")
            s.commandConfirmationDetail = "Tap to open Sound settings"
            s.commandConfirmationIcon = "mic.slash"
            s.commandConfirmationTarget = .soundSettings
            s.commandConfirmationAt = snapshotNow
        }
        // Sound reached the microphone but no words came out of it: one line, news only,
        // so it takes no tap.
        renderPill(dir, name: "pill-17d-heard-nothing") { s in
            s.phase = .idle
            s.commandConfirmation = "Heard nothing"
            s.commandConfirmationDetail = ""
            s.commandConfirmationIcon = "waveform"
            s.commandConfirmationTarget = .none
            s.commandConfirmationAt = snapshotNow
        }
        // The x on the live bar (notch PR 9). pill-0b is the plain bar with the x. This one is
        // the crowded trailing wing: a meeting is next, so the state word is a chip, then the x,
        // then the orb.
        renderPill(dir, name: "pill-18-recording-cancel-control") { s in
            s.phase = .recording
            s.handsFreeActive = true
            s.audioLevel = 0.3
            s.now.seed(events: mockDay())
        }
        // The x ended a dictation that had words: Cancelled, and Keep text for 6 s.
        renderPill(dir, name: "pill-18b-cancelled-keep-text") { s in
            s.phase = .idle
            s.cancelledSlot = CancelledSlot(
                text: "Ship the notch transcript today and see how it reads.", at: snapshotNow)
            s.cancelledAt = snapshotNow
        }
        // The x ended a dictation with no words: one line for 1.1 s, no tap.
        renderPill(dir, name: "pill-18c-cancelled-beat") { s in
            s.phase = .idle
            s.commandConfirmation = "Cancelled"
            s.commandConfirmationDetail = ""
            s.commandConfirmationIcon = "xmark"
            s.commandConfirmationTarget = .none
            s.commandConfirmationWindow = AppState.cancelledBeatDuration
            s.commandConfirmationAt = snapshotNow
        }
        renderPill(dir, name: "pill-4-failed") { s in
            s.phase = .failed("The network appears to be offline")
            s.failedAt = snapshotNow
            s.statusMessage = "Transcription failed: The network appears to be offline"
        }
        renderPill(dir, name: "pill-5-undelivered") { s in
            s.phase = .idle
            s.undeliveredText = "Ship the notch transcript today and see how it reads."
            s.undeliveredTranscriptAt = snapshotNow
        }
        // Accessibility is off, so nothing was typed: Copy, and a way to the pane.
        renderPill(dir, name: "pill-5b-undelivered-no-accessibility") { s in
            s.phase = .idle
            s.undeliveredText = "Ship the notch transcript today and see how it reads."
            s.undeliveredNeedsAccessibility = true
            s.undeliveredTranscriptAt = snapshotNow
        }
        // A call app took the mic: the one-time offer to take notes.
        renderPill(dir, name: "pill-12-meeting-detected") { s in
            s.phase = .idle
            s.meetings.seedPromptForSnapshot(DetectedCall(
                name: "Slack huddle", bundleFamily: "com.tinyspeck.slackmacgap",
                calendarTitle: "Design review"))
        }
        renderPill(dir, name: "pill-12b-meeting-notes-saved") { s in
            s.phase = .idle
            s.meetings.seedReadyForSnapshot(title: "Design review")
        }
        renderMeetingLive(dir)
        renderMeetingsRecording(dir, viewModel: viewModel)
        renderMeetingsList(dir)
        renderMeetingView(dir)
        renderPill(dir, name: "pill-6-bluetooth") { s in
            s.phase = .idle
            s.bluetoothInputActive = true
        }
        // A reminder that has come due — this is where the app's own scheduled
        // alerts land instead of Notification Centre.
        renderPill(dir, name: "pill-6b-due-reminder") { s in
            s.phase = .idle
            s.dueReminder = ReminderItem(
                title: "Call Migner",
                dueDate: snapshotNow,
                alertStyle: .notification
            )
            s.dueReminderAt = snapshotNow
        }
        // …and the same band after the checkbox has been ticked, which holds for a
        // short undo window rather than vanishing on the click.
        renderPill(dir, name: "pill-6c-due-reminder-done") { s in
            s.phase = .idle
            s.dueReminder = ReminderItem(
                title: "Call Migner",
                dueDate: snapshotNow,
                alertStyle: .notification
            )
            s.dueReminderAt = snapshotNow
            s.dueReminderCompleted = true
        }
        // An assistant answer being read aloud: the calendar glyph gives way to the
        // speaker, and the band's expiry clock is paused for the duration.
        renderPill(dir, name: "pill-6d-day-summary-speaking") { s in
            s.phase = .idle
            s.activeDaySummary = DaySummary(
                headline: "Three meetings, first at ten.",
                detail: "From Work calendar",
                events: [], gaps: [], scopedTo: nil)
            s.daySummaryAt = snapshotNow
            s.daySummaryWasSpoken = true
            s.isSpeakingAnswer = true
        }
        // A long assistant answer: more than one band line, so it opens the coding
        // agent's expanded reply, with Copy, instead of being cut to one line.
        renderPill(dir, name: "pill-6e-answer-long") { s in
            s.phase = .idle
            s.activeDaySummary = DaySummary(
                headline: "Three meetings today, and the first is the design review at ten. "
                    + "Lunch with Priya is at one, in the usual place. The vendor call at four "
                    + "moved to Thursday, so the afternoon is free after two.",
                detail: "From Work calendar",
                events: [], gaps: [], scopedTo: nil,
                question: "What does my day look like?")
            s.daySummaryAt = snapshotNow
        }
        // The assistant working, captioned by the connector it's waiting on rather
        // than by one static "Working on it" for the whole 30-second budget. The
        // chord suppresses the paste, so this row is the only thing saying the words
        // went anywhere.
        renderPill(dir, name: "pill-7b-agent-reading-calendar") { s in
            s.phase = .idle
            s.isPolishing = true
            s.commandAgentRunning = true
            s.agentActivity = .running(tool: "list_calendar_events", target: "Personal")
        }
        // An unqualified read merges every calendar, so it says so rather than
        // naming one of them.
        renderPill(dir, name: "pill-7c-agent-all-calendars") { s in
            s.phase = .idle
            s.isPolishing = true
            s.commandAgentRunning = true
            s.agentActivity = .running(tool: "list_calendar_events", target: nil)
        }
        // A second connector in the same run — the caption follows the work across.
        renderPill(dir, name: "pill-7d-agent-posting-to-slack") { s in
            s.phase = .idle
            s.isPolishing = true
            s.commandAgentRunning = true
            s.agentActivity = .running(tool: "send_message", target: "#eng-standup")
        }
        // The regression check on the wing: a long connection name must widen the
        // bar, not slide under the camera housing. If the caption here is clipped or
        // runs into the housing, `maxStateLabelWing` is too small.
        renderPill(dir, name: "pill-7e-agent-long-connector-name") { s in
            s.phase = .idle
            s.isPolishing = true
            s.commandAgentRunning = true
            s.agentActivity = .running(
                tool: "list_calendar_events", target: "Personal Google Calendar")
        }
        // The static mark while the user's endpoint answers: the words are leaving the
        // Mac while it shows, so it leads the caption and never animates.
        renderPill(dir, name: "pill-7f-agent-your-endpoint") { s in
            s.phase = .idle
            s.isPolishing = true
            s.commandAgentRunning = true
            s.commandAgentTier = .endpoint
            s.agentActivity = .running(tool: "list_calendar_events", target: "Personal")
        }
        // The same mark while the connected tool answers.
        renderPill(dir, name: "pill-7g-agent-claude-code") { s in
            s.phase = .idle
            s.isPolishing = true
            s.commandAgentRunning = true
            s.commandAgentTier = .claudeCode
            s.agentActivity = .running(tool: "list_calendar_events", target: "Personal")
        }
        // The consent card for a connector write — the one banner that carries three
        // buttons beside its two lines, so it takes the *wide* surface. These two
        // renders are the regression check on the card that shipped unreadable: raw
        // arguments ("start: 2026-08-08T09:00:00+05:30 · title: Work · when: …")
        // under "Add an event to Personal on Personal", laid out at banner width
        // with `fixedSize`, which ran the words off both edges and pushed Once /
        // Always / No out past the band's clip where they couldn't be clicked.
        renderPill(dir, name: "pill-9-approval-calendar") { s in
            s.phase = .idle
            let start = snapshotNow
            s.approvals.seedPendingForSnapshot(PendingApproval(
                tool: "create_calendar_event",
                instanceID: UUID(),
                instanceLabel: "Personal",
                target: "Personal",
                arguments: [
                    "title": "Work",
                    "when": "tomorrow at nine",
                    "start": ConnectorHTTP.iso8601(from: start),
                    "end": ConnectorHTTP.iso8601(from: start.addingTimeInterval(30 * 60)),
                    ToolDescriptor.instanceArgument: "Personal",
                ]))
        }
        // A dictated message body has no length limit, so this is the case that
        // decides whether the payload gives way or the answers do. The three buttons
        // must be whole and on-band; the quoted text truncates at the tail.
        renderPill(dir, name: "pill-9b-approval-long-message") { s in
            s.phase = .idle
            s.approvals.seedPendingForSnapshot(PendingApproval(
                tool: "send_message",
                instanceID: UUID(),
                instanceLabel: "Work",
                target: "#eng-standup",
                arguments: [
                    "channel": "#eng-standup",
                    "text": "Running about ten minutes late this morning, please start "
                        + "without me and I'll catch up on the thread afterwards.",
                    ToolDescriptor.instanceArgument: "Work",
                ]))
        }
        // A message past four lines: the whole text is in the scroll area, so it is
        // never cut at the tail, and the foot fades while more is below. Once carries
        // the one filled capsule and Always the quiet one.
        renderPill(dir, name: "pill-9k-approval-message-scrolls") { s in
            s.phase = .idle
            s.approvals.seedPendingForSnapshot(PendingApproval(
                tool: "send_message",
                instanceID: UUID(),
                instanceLabel: "Work",
                target: "#eng-standup",
                arguments: [
                    "channel": "#eng-standup",
                    "text": "Running about ten minutes late this morning, please start without me "
                        + "and I'll catch up on the thread afterwards. The release notes are in "
                        + "the doc, the rollout plan is unchanged, and Priya owns the support "
                        + "rota until I am back. If the build goes red before eleven, page me "
                        + "and do not wait for the standup to finish.",
                    ToolDescriptor.instanceArgument: "Work",
                ]))
        }
        // The same card after the run read connector text: Once and No only, because
        // the target may come from text other people wrote, and the warning line
        // under the headline.
        renderPill(dir, name: "pill-9c-approval-after-read") { s in
            s.phase = .idle
            s.approvals.seedPendingForSnapshot(PendingApproval(
                tool: "send_message",
                instanceID: UUID(),
                instanceLabel: "Work",
                target: "#eng-standup",
                arguments: ["channel": "#eng-standup", "text": "Shipping the fix now."],
                grantOffered: false))
        }
        // The case the warning exists for: a message the model built from text it
        // read. The payload is long, so this checks the warning keeps its own line,
        // the payload keeps its full width, and Once / No stay whole on the band.
        renderPill(dir, name: "pill-9d-approval-after-read-long") { s in
            s.phase = .idle
            s.approvals.seedPendingForSnapshot(PendingApproval(
                tool: "send_message",
                instanceID: UUID(),
                instanceLabel: "Work",
                target: "#general",
                arguments: [
                    "channel": "#general",
                    "text": "I quit, effective today. Please remove my access and "
                        + "don't contact me about any of the open projects.",
                    ToolDescriptor.instanceArgument: "Work",
                ],
                grantOffered: false))
        }
        // The device route: a card with no connector behind it, scoped to This Mac.
        // An app keeps Always; the payload line says what a yes does.
        renderPill(dir, name: "pill-9e-approval-open-app") { s in
            s.phase = .idle
            s.approvals.seedPendingForSnapshot(PendingApproval(
                tool: "open_app",
                instanceID: DeviceToolCatalog.thisMacID,
                instanceLabel: DeviceToolCatalog.thisMacLabel,
                target: "Figma",
                arguments: ["app": "Figma"]))
        }
        // A link: never Always, the host in the headline, and the whole address
        // wrapped onto the lines the card reserved for it rather than cut.
        renderPill(dir, name: "pill-9f-approval-open-url") { s in
            s.phase = .idle
            let link = "https://github.com/corkkam/whisper-master/pull/72/files?diff=split&w=1"
                + "#diff-4f2c1a9e0b7d3f8a6c5e2d1b0a9f8e7d"
            s.approvals.seedPendingForSnapshot(PendingApproval(
                tool: "open_url",
                instanceID: DeviceToolCatalog.thisMacID,
                instanceLabel: DeviceToolCatalog.thisMacLabel,
                target: link,
                arguments: ["url": link],
                grantable: false))
        }
        // The longest link the card accepts, in a tainted run: three wrapped lines
        // plus the warning, and the tail of the address still on the band.
        renderPill(dir, name: "pill-9g-approval-open-url-longest") { s in
            s.phase = .idle
            let head = "https://docs.example.com/guides/setup/whisper-master/agent-mode/device-tools/"
            let link = head + String(repeating: "x", count: DeviceToolCatalog.maxURLLength - head.count - 4)
                + "/end"
            s.approvals.seedPendingForSnapshot(PendingApproval(
                tool: "open_url",
                instanceID: DeviceToolCatalog.thisMacID,
                instanceLabel: DeviceToolCatalog.thisMacLabel,
                target: link,
                arguments: ["url": link],
                grantOffered: false,
                grantable: false))
        }
        // A note filed after a read: a short one stays centred as plain text, a CJK
        // one gets its real height, and a long one fades at the foot of its scroll area.
        func noteCard(_ body: String, title: String? = nil) -> PendingApproval {
            var arguments = ["body": body]
            if let title { arguments["title"] = title }
            return PendingApproval(
                tool: "create_note",
                instanceID: DeviceToolCatalog.thisMacID,
                instanceLabel: DeviceToolCatalog.thisMacLabel,
                target: DeviceToolCatalog.thisMacLabel,
                arguments: arguments,
                grantOffered: false,
                grantable: false)
        }
        renderPill(dir, name: "pill-9h-approval-note-short") { s in
            s.phase = .idle
            s.approvals.seedPendingForSnapshot(noteCard("Call the vendor back", title: "Vendor"))
        }
        renderPill(dir, name: "pill-9i-approval-note-wide") { s in
            s.phase = .idle
            s.approvals.seedPendingForSnapshot(noteCard(
                "\u{91D1}\u{66DC}\u{65E5}\u{307E}\u{3067}\u{306B}\u{898B}\u{7A4D}\u{3082}\u{308A}"
                    + "\u{3092}\u{9001}\u{308B}\u{3002}"
                    + String(repeating: "\u{65B0}\u{3057}\u{3044}\u{4FA1}\u{683C}\u{8868}\u{3092}"
                        + "\u{78BA}\u{8A8D}\u{3059}\u{308B}\u{3002}", count: 6)))
        }
        renderPill(dir, name: "pill-9j-approval-note-long") { s in
            s.phase = .idle
            s.approvals.seedPendingForSnapshot(noteCard(
                "Dana says the launch moved to Friday. The deck needs the new pricing slide, "
                    + "the support rota changes next week, and legal wants the terms page "
                    + "reviewed before anything goes out. Sam owns the press note and the "
                    + "blog post. The demo video is still at the agency, due Thursday, and "
                    + "the beta list closes on Wednesday night.",
                title: "Launch"))
        }
        // "Make this shorter": the rewrite on the band with its line breaks, and
        // nothing typed until Replace.
        renderPill(dir, name: "pill-14-draft-replace") { s in
            s.phase = .idle
            s.agentDraft = AgentDraft(
                kind: .replaceSelection,
                text: "Hi Sam,\n\nThe numbers are in and they look good. Revenue is up 12% "
                    + "on last quarter, mostly from the new plan.\n\nDana",
                app: SelectionReader.FrontApp(bundleID: "com.apple.mail", name: "Mail", pid: 1),
                selection: "The quarterly numbers came in this morning.",
                copyOnlyReason: nil)
            s.agentDraftAt = snapshotNow
        }
        // A 300-character unbroken token (a key, a long link): the band counts every
        // line it wraps to, so the tail is on the band rather than clipped.
        renderPill(dir, name: "pill-14c-draft-long-token") { s in
            s.phase = .idle
            s.agentDraft = AgentDraft(
                kind: .insertText,
                text: "Here is the token:\n" + String(repeating: "a1B2c3D4e5", count: 29) + "ENDTOKEN!!",
                app: SelectionReader.FrontApp(bundleID: "com.apple.Notes", name: "Notes", pid: 1),
                selection: nil,
                copyOnlyReason: nil)
            s.agentDraftAt = snapshotNow
        }
        // A multi-line draft for a terminal: copy only, and the band says why.
        renderPill(dir, name: "pill-14b-draft-copy-only") { s in
            s.phase = .idle
            s.agentDraft = AgentDraft(
                kind: .insertText,
                text: "cd ~/code/whisper-master\nswift test --filter DeviceToolRunnerTests",
                app: SelectionReader.FrontApp(bundleID: "com.apple.Terminal", name: "Terminal", pid: 1),
                selection: nil,
                copyOnlyReason: AgentDraft.multiLineInTerminal)
            s.agentDraftAt = snapshotNow
        }
        // A coding agent asking to run a command. Same three answers as the connector
        // card above, because it is the same question: the payload is unbounded, so
        // it must be the words that give way and never the buttons.
        renderPill(dir, name: "pill-10-agent-run") { s in
            s.phase = .idle
            s.agents.seedForSnapshot(
                ask: .approval(
                    AgentApproval(
                        requestID: "r1", tool: "Bash",
                        headline: "Run  rm -rf build/ && swift build -c release",
                        detail: "whisper-master",
                        payload: "rm -rf build/ && swift build -c release",
                        cardTitle: "Run a shell command")),
                sessions: [
                    AgentSession(
                        id: "s1", repo: "whisper-master", state: .awaitingPermission),
                    AgentSession(
                        id: "s2", repo: "kunai", state: .running,
                        activity: "Editing loop.go",
                        turnStartedAt: Int64(AppClock.now.addingTimeInterval(-17).timeIntervalSince1970 * 1000)),
                    AgentSession(id: "s3", repo: "landing-page", state: .idle),
                ])
        }
        // The same card for a command too long for three lines: four lines show, the
        // rest scrolls under the fade, and the command is whole in the scroll area,
        // never cut at the tail of a headline.
        renderPill(dir, name: "pill-10n-agent-run-long-command") { s in
            s.phase = .idle
            let command = "swift build --disable-keychain 2>&1 | tail -40 && swift test --disable-keychain "
                + "--filter \"ApprovalCopyTests|NotchAgentPanelTests|AgentAskTests\" 2>&1 | tail -60 "
                + "&& bash eval/text-cleanup/run-eval.sh --suite polish --model Qwen3-4B-Instruct-2507-4bit "
                + "&& git -C ../typing-sucks status --short && echo finished"
            s.agents.seedForSnapshot(
                ask: .approval(
                    AgentApproval(
                        requestID: "r1", tool: "Bash", headline: "Run  \(command)",
                        detail: "whisper-master", payload: command,
                        cardTitle: "Run a shell command")),
                sessions: [
                    AgentSession(id: "s1", repo: "whisper-master", state: .awaitingPermission),
                    AgentSession(id: "s2", repo: "kunai", state: .running),
                ])
        }
        // The choice card: options are model-authored sentences, so they stack and
        // the band grows a row at a time. This is the case that proves a choice is
        // not the approval card with different words.
        renderPill(dir, name: "pill-10b-agent-choice") { s in
            s.phase = .idle
            s.agents.seedForSnapshot(
                ask: .choice(
                    AgentChoice(
                        requestID: "r2",
                        questions: [
                            .init(
                                text: "How should the retry back off?",
                                header: "Retry", multiSelect: false,
                                options: [
                                    "Exponential, capped at 30s",
                                    "Fixed 5s between attempts",
                                    "Give up after the first failure",
                                ])
                        ],
                        context: "whisper-master"),
                ),
                sessions: [
                    AgentSession(id: "s1", repo: "whisper-master", state: .awaitingPermission),
                    AgentSession(id: "s2", repo: "kunai", state: .idle),
                ])
        }
        // The surface you open rather than the one that interrupts you: a tap of the
        // agent key. Rows, not cards — the version with three equal cards read as a
        // dropdown menu pinned under the notch.
        renderPill(dir, name: "pill-10c-agent-glance") { s in
            s.phase = .idle
            s.agents.seedGlanceForSnapshot(sessions: [
                AgentSession(
                    id: "s1", repo: "whisper-master", state: .awaitingPermission,
                    activity: "Run  rm -rf build/"),
                AgentSession(
                    id: "s2", repo: "kunai", state: .running,
                    activity: "Editing internal/session/loop.go",
                    turnStartedAt: Int64(
                        AppClock.now.addingTimeInterval(-17).timeIntervalSince1970 * 1000)),
                AgentSession(id: "s3", repo: "landing-page", state: .idle),
            ])
        }
        // Mid-turn: the slim row, not the panel. A turn runs for minutes, and a
        // panel-height band over the menu bar for minutes is an obstruction rather
        // than ambient awareness. This must stay the same height as the dictation
        // row it borrows its shape from.
        renderPill(dir, name: "pill-10e-agent-working") { s in
            s.phase = .idle
            s.agents.seedGlanceForSnapshot(
                sessions: [
                    AgentSession(
                        id: "s1", repo: "whisper-master", state: .running,
                        activity: "Editing NotchGlow.swift",
                        turnStartedAt: Int64(
                            AppClock.now.addingTimeInterval(-17).timeIntervalSince1970 * 1000))
                ],
                openSessionID: "s1")
            s.agents.reveal(sessionID: "s1")
        }
        // ---- The ambient row: what is relevant right now, in the leading wing ----
        // The notch at rest with a meeting inside its horizon. No orb: nothing is
        // running, and an orb here would claim otherwise.
        renderPill(dir, name: "pill-11-now-meeting") { s in
            s.phase = .idle
            s.now.seed(events: mockDay())
        }
        // A reminder that has gone past. Ember, because it is the user's own thing,
        // and it carries the checkbox — the one control the ambient row offers.
        renderPill(dir, name: "pill-11b-now-overdue") { s in
            s.phase = .idle
            seedOverdueReminder(s)
            s.now.seed(events: [])
        }
        // Both at once: dictating *and* a meeting three minutes out. This is the
        // case the whole surface exists for — the state word demotes to a chip
        // beside the orb so the day can keep the leading wing.
        renderPill(dir, name: "pill-11c-now-while-dictating") { s in
            s.phase = .recording
            s.audioLevel = 0.4
            s.now.seed(events: mockDay())
        }
        // The delivered beat with a meeting three minutes out: the day keeps the leading
        // wing, and the check takes the orb's slot with no word beside it.
        renderPill(dir, name: "pill-11e-now-delivered") { s in
            s.phase = .idle
            s.deliveredAt = snapshotNow
            s.now.seed(events: mockDay())
        }
        // A coding agent mid-turn with a reminder overdue. Same swap, and the proof
        // that a running agent no longer pushes the day off the bezel.
        renderPill(dir, name: "pill-11d-now-while-agent-works") { s in
            s.phase = .idle
            seedOverdueReminder(s)
            s.now.seed(events: [])
            s.agents.seedGlanceForSnapshot(
                sessions: [
                    AgentSession(
                        id: "s1", repo: "whisper-master", state: .running,
                        activity: "Editing NotchGlow.swift",
                        turnStartedAt: Int64(
                            AppClock.now.addingTimeInterval(-72).timeIntervalSince1970 * 1000))
                ],
                openSessionID: "s1")
            s.agents.reveal(sessionID: "s1")
        }
        // A long title on the day alone: the bar keeps its base width and the title is cut at
        // its tail, so it does not resize with each title.
        renderPill(dir, name: "pill-11f-now-long-title") { s in
            s.phase = .idle
            s.now.seed(events: [
                DayEvent(
                    id: "m5", title: "Quarterly planning review with the whole platform team",
                    start: AppClock.now.addingTimeInterval(8 * 60),
                    end: AppClock.now.addingTimeInterval(68 * 60),
                    isAllDay: false, calendarTitle: "Work", sourceTitle: "Google",
                    instanceLabel: "Work",
                    joinURL: URL(string: "https://acme.zoom.us/j/9182736450"))
            ])
        }
        // The finished turn, as one banner line: the same icon-title-subtitle shape
        // every other band in this app uses. It replaced a dense transcript with role
        // labels and monospaced tool rows, which was a log file on the bezel.
        renderPill(dir, name: "pill-10d-agent-reply") { s in
            s.phase = .idle
            s.agents.seedReplyForSnapshot(
                session: AgentSession(id: "s1", repo: "whisper-master", state: .idle),
                reply: "Cleared the build and rewrote the route assertion to wait on the "
                    + "rebuilt engine instead of a fixed delay.",
                duration: 192)
        }
        // The same reply, clicked open (or arriving open via the Settings toggle):
        // full markdown as prose and code, what changed, and where the rest lives.
        renderPill(dir, name: "pill-10f-agent-reply-expanded") { s in
            s.phase = .idle
            s.agents.seedReplyForSnapshot(
                session: AgentSession(id: "s1", repo: "whisper-master", state: .idle),
                reply: """
                    Ran both. Here's what's available:

                    ## Toolchain

                    | tool | version |
                    |---|---|
                    | swift | 6.3.3, arm64-apple-macosx26.0 |
                    | xcodebuild | Xcode 26.6, build 17F113 |
                    | xcodegen | 2.44.1 |

                    ## Worktrees

                    ```
                    ~/conductor/workspaces/whisper-master/hat-yai        mic-testing-transcribes-wrong  fdb7411
                    ~/conductor/workspaces/whisper-master/pattaya        feat/notch-agent-surface       7140bb5
                    ~/conductor/workspaces/whisper-master/san-francisco  ux-onbaord-better              dd1a7cd
                    ```

                    All 42 tests pass. The flake was the fixed delay racing the \
                    engine rebuild on slower runs.

                    ## What is still parked

                    1. **1.1.0 is stuck mid-release.** Beta.4 shipped the audio \
                    crash fix, `release/1.1.0` is still open on origin, and nothing \
                    has been merged to `main` or tagged.
                    2. **A bug branch that may or may not be dead.** \
                    `mic-testing-transcribes-wrong` is parked in the `hat-yai` \
                    worktree, and CLAUDE.md describes that bug as fixed.
                    3. **Four worktrees carrying unmerged branches**, which is more \
                    parked work than the branch list suggested.
                    """,
                duration: 192,
                prompt: "Fix the flaky audio route test, and clear the build first.",
                turnEvents: Array(sessionTranscriptEvents.dropFirst()))
            s.agents.toggleReplyExpansion()
        }
        // The commonest turn of all: a question that called no tools and changed
        // nothing. There is no run to put in a rail, so the question goes full
        // width and the answer takes the whole card — a 306pt strip holding one
        // line beside a full answer was a third of the surface doing nothing.
        // The glance with a session on another machine. Sessions live on the machine
        // that runs them, so a client talking only to its own Mac saw only its own.
        renderPill(dir, name: "pill-10m-agent-glance-fleet") { s in
            s.phase = .idle
            var remote = AgentSession(
                id: "s9", repo: "kunai", state: .running,
                activity: "Editing internal/session/loop.go",
                turnStartedAt: Int64(AppClock.now.addingTimeInterval(-42).timeIntervalSince1970 * 1000))
            remote.machineID = "linux-1"
            remote.machineLabel = "linux"
            s.agents.seedGlanceForSnapshot(sessions: [
                AgentSession(
                    id: "s1", repo: "whisper-master", state: .awaitingPermission,
                    activity: "Run  swift test"),
                remote,
                AgentSession(id: "s3", repo: "landing-page", state: .idle),
            ])
        }
        // Another session, out of sight, blocked on a permission. A pointer, not the
        // card: we hold one socket, so we do not have that session's question, and
        // rendering a guess at it would be worse than saying nothing.
        renderPill(dir, name: "pill-10k-agent-nudge-needs-you") { s in
            s.phase = .idle
            s.agents.seedNudgeForSnapshot(
                AgentAttention.Event(sessionID: "s2", repo: "kunai", kind: .needsYou),
                sessions: [
                    AgentSession(id: "s1", repo: "whisper-master", state: .running),
                    AgentSession(id: "s2", repo: "kunai", state: .awaitingPermission),
                ])
        }
        renderPill(dir, name: "pill-10l-agent-nudge-finished") { s in
            s.phase = .idle
            s.agents.seedNudgeForSnapshot(
                AgentAttention.Event(sessionID: "s3", repo: "landing-page", kind: .finished),
                sessions: [AgentSession(id: "s3", repo: "landing-page", state: .idle)])
        }
        // The shape a real answer actually has: bold section headers, bullet lists,
        // and a closing paragraph. Before the parser split on blank lines this whole
        // reply was one prose block, so the verdict swallowed it and the line cap cut
        // everything after the first bullet.
        renderPill(dir, name: "pill-10j-agent-reply-sections") { s in
            s.phase = .idle
            s.agents.seedReplyForSnapshot(
                session: AgentSession(id: "s1", repo: "whisper-master", state: .idle),
                reply: """
                    Contents of `/Users/ninja/coding/whisper-master`:

                    **Source & build**

                    - `Sources/` — the app code
                    - `Tests/` — SwiftPM test target
                    - `Resources/` — Info.plist, assets
                    - `Scripts/` — bundle/release/install/dmg scripts
                    - `project.yml` — XcodeGen source of truth
                    - `.build/`, `build/` — build output

                    **Other top-level dirs**

                    - `eval/` — text-cleanup evaluation engine
                    - `docs/` — specs and docs
                    - `.claude/`, `.context/`, `.github/`, `.vscode/`

                    **Files**

                    - `CLAUDE.md` (90k), `README.md`, `whats-new.json`
                    - `.env`, `.env.example`, `.gitignore`, `.DS_Store`
                    - `DeveloperID.p12` — signing cert

                    Also, there's no `graphify-out/` here despite the CLAUDE.md graphify \
                    section, so the graph hasn't been generated in this clone.
                    """,
                duration: 14,
                prompt: "Tell me, what are the things available in the directory? Again, it's a test.")
            s.agents.toggleReplyExpansion()
        }
        // Prose only, filling the body exactly: the case where the foot rule was
        // drawn straight through the last line of the answer.
        renderPill(dir, name: "pill-10i-agent-reply-prose") { s in
            s.phase = .idle
            s.agents.seedReplyForSnapshot(
                session: AgentSession(id: "s1", repo: "whisper-master", state: .idle),
                reply: """
                    Got it — testing wrapped.

                    Whenever you want to get back to actual work, the 1.1.0 release and \
                    those four parked worktrees are still sitting there.
                    """,
                duration: 3,
                prompt: "That is all for now, thanks.")
            s.agents.toggleReplyExpansion()
        }
        // The small turn: a fence and one short sentence under it. It is the shape
        // that read as "two things floating in a wide band" — the verdict slot empty
        // because the reply did not open with prose.
        renderPill(dir, name: "pill-10h-agent-reply-small") { s in
            s.phase = .idle
            s.agents.seedReplyForSnapshot(
                session: AgentSession(id: "s1", repo: "whisper-master", state: .idle),
                reply: """
                    ```
                    CLAUDE.md  README.md  project.yml  Package.swift  Package.resolved
                    whats-new.json  .env  .env.example  .gitignore  DeveloperID.p12
                    ```

                    11 files at the root, and none of them are generated.
                    """,
                duration: 4,
                prompt: "Please again tell me what are the things there.")
            s.agents.toggleReplyExpansion()
        }
        renderPill(dir, name: "pill-10g-agent-reply-answer-only") { s in
            s.phase = .idle
            s.agents.seedReplyForSnapshot(
                session: AgentSession(id: "s1", repo: "whisper-master", state: .idle),
                reply: """
                    Too vague for me to guess well — "things" could be files, \
                    directories, tools, branches, issues, or capabilities. I've covered \
                    each of those at some point.

                    Per directory:

                    ```
                    Sources/     WhisperMaster/ → 21 modules
                    Tests/       WhisperMasterTests/ → 50 test files + Fixtures/
                    Resources/   AppIcon.icns  Info.plist  WhisperMaster.entitlements
                    Scripts/     14 files — bundle.sh release.sh install.sh dev-install.sh
                    eval/        dashboard/  text-cleanup/
                    docs/        design/  superpowers/  supabase-clerk-integration.md
                    .github/     CI workflows
                    ```

                    Generated or scratch, nothing meaningful inside: `.build/`, \
                    `build/`, `.context/`, `.swiftpm/`, `WhisperMaster.xcodeproj/`, \
                    `.git/`.
                    """,
                duration: 9,
                prompt: "So tell me what are there in the directories.")
            s.agents.toggleReplyExpansion()
        }
        renderPill(dir, name: "pill-7-polishing") { s in
            s.phase = .idle
            s.isPolishing = true
            s.transcript.latestConfirmed = "so like let's ship the notch transcript today"
        }
        // The polished beat is now the only band that carries text, so it is where
        // the wrap and the rolling window get exercised.
        renderPill(dir, name: "pill-8-polished") { s in
            s.phase = .idle
            s.polishedText = "Let's ship the notch transcript today."
            s.polishedAt = snapshotNow
        }
        // Two wrapped lines — the band has grown a row but nothing has scrolled.
        renderPill(dir, name: "pill-8b-polished-two-lines") { s in
            s.phase = .idle
            s.polishedText = "Let's ship the notch transcript today and see how it reads once the words start wrapping onto a second line."
            s.polishedAt = snapshotNow
        }
        // Past three lines — the oldest text has scrolled off behind the top fade.
        renderPill(dir, name: "pill-8c-polished-scrolled") { s in
            s.phase = .idle
            s.polishedText = "Yesterday I walked down to the harbour to watch the boats come in. The water was calm and the air smelled like salt and diesel. An old fisherman was mending his net on the dock and he nodded at me as I passed. Further along, a group of kids were dropping crab lines off the pier and shouting every time one of them caught something."
            s.polishedAt = snapshotNow
        }

        // ---- A capture is always visible (`NotchCaptureMarks`) ----
        // A meeting being recorded, nothing else going on: one ember dot in a badge-wide
        // surface, no orb, because nothing is running that an orb could claim.
        renderPill(dir, name: "pill-16-capture-rest") { s in
            s.phase = .idle
            seedCapture(s, minutes: 12)
        }
        // The next meeting while one is recorded: the dot is the prefix of the day item, and
        // the "Rec" label gives way to it. Join stays the one control.
        renderPill(dir, name: "pill-16k-capture-with-next-meeting") { s in
            s.phase = .idle
            seedCapture(s, minutes: 12)
            s.now.seed(events: mockDay())
        }
        // The same with a dictation: dot, the late reminder, the chip and the orb in one row.
        renderPill(dir, name: "pill-16l-capture-with-overdue-while-dictating") { s in
            s.phase = .recording
            s.audioLevel = 0.3
            seedCapture(s, minutes: 12)
            seedOverdueReminder(s)
            s.now.seed(events: [])
        }
        // The dot was clicked: the stop band, under the dot's own row. The dot stays in the top row.
        renderPill(dir, name: "pill-16m-capture-stop-band") { s in
            s.phase = .idle
            seedCapture(s, minutes: 12)
            s.meetingStopAt = snapshotNow
        }
        // The longest title: "1h 12m".
        renderPill(dir, name: "pill-16n-capture-stop-band-hours") { s in
            s.phase = .idle
            seedCapture(s, minutes: 72)
            s.meetingStopAt = snapshotNow
        }
        // A dictation inside the meeting: the minutes lead, the state word is the chip.
        renderPill(dir, name: "pill-16b-capture-while-dictating") { s in
            s.phase = .recording
            s.audioLevel = 0.3
            seedCapture(s, minutes: 12)
        }
        // The longest wing: "1h 12m", and the longest state word.
        renderPill(dir, name: "pill-16c-capture-hours-hands-free") { s in
            s.phase = .recording
            s.handsFreeActive = true
            s.audioLevel = 0.3
            seedCapture(s, minutes: 72)
        }
        // A band that hides the dictation row. The leading mark and the chip with the
        // orb ride the band's top row, beside the housing.
        renderPill(dir, name: "pill-16d-capture-over-approval-while-dictating") { s in
            s.phase = .recording
            s.audioLevel = 0.3
            seedCapture(s, minutes: 12)
            seedCaptureApproval(s)
        }
        renderPill(dir, name: "pill-16e-capture-over-approval") { s in
            s.phase = .idle
            seedCapture(s, minutes: 12)
            seedCaptureApproval(s)
        }
        renderPill(dir, name: "pill-16f-capture-over-agent-ask-while-dictating") { s in
            s.phase = .recording
            s.audioLevel = 0.3
            seedCapture(s, minutes: 12)
            s.agents.seedForSnapshot(
                ask: .approval(
                    AgentApproval(
                        requestID: "r1", tool: "Bash",
                        headline: "Run  rm -rf build/ && swift build -c release",
                        detail: "whisper-master")),
                sessions: [
                    AgentSession(id: "s1", repo: "whisper-master", state: .awaitingPermission),
                    AgentSession(id: "s2", repo: "kunai", state: .idle),
                ])
        }
        renderPill(dir, name: "pill-16g-capture-over-agent-choice-while-dictating") { s in
            s.phase = .recording
            s.audioLevel = 0.3
            seedCapture(s, minutes: 12)
            s.agents.seedForSnapshot(
                ask: .choice(
                    AgentChoice(
                        requestID: "r2",
                        questions: [
                            .init(
                                text: "How should the retry back off?",
                                header: "Retry", multiSelect: false,
                                options: ["Exponential, capped at 30s", "Fixed 5s between attempts"])
                        ],
                        context: "whisper-master")),
                sessions: [
                    AgentSession(id: "s1", repo: "whisper-master", state: .awaitingPermission),
                    AgentSession(id: "s2", repo: "kunai", state: .idle),
                ])
        }
        // A coding agent mid-turn: its caption takes the chip, as it does for the day.
        renderPill(dir, name: "pill-16h-capture-agent-working") { s in
            s.phase = .idle
            seedCapture(s, minutes: 12)
            s.agents.seedGlanceForSnapshot(
                sessions: [
                    AgentSession(
                        id: "s1", repo: "whisper-master", state: .running,
                        activity: "Editing NotchGlow.swift",
                        turnStartedAt: Int64(
                            AppClock.now.addingTimeInterval(-17).timeIntervalSince1970 * 1000))
                ],
                openSessionID: "s1")
            s.agents.reveal(sessionID: "s1")
        }
        // A banner-width band: the dot only, in its top row.
        renderPill(dir, name: "pill-16i-capture-over-undelivered") { s in
            s.phase = .idle
            seedCapture(s, minutes: 12)
            s.undeliveredText = "Ship the notch transcript today and see how it reads."
            s.undeliveredTranscriptAt = snapshotNow
        }
        // The delivered beat during a capture: the dot and its minutes lead, the check trails.
        renderPill(dir, name: "pill-16j-capture-delivered") { s in
            s.phase = .idle
            s.deliveredAt = snapshotNow
            seedCapture(s, minutes: 12)
        }
        // The same meeting on the hover panel: the first line of the Today column.
        AppClock.pinned = snapshotNow
        let captureState = AppState()
        seedMockData(captureState)
        seedCapture(captureState, minutes: 12)
        AppClock.pinned = nil
        renderQuickActions(dir, name: "quick-actions-recording", state: captureState)
        for session in captureSessions { session.discardForTermination() }
        captureSessions.removeAll()

        print("Snapshots written to \(dir.path)")
        exit(0)
    }

    /// Render the notch onboarding band in a single pinned beat, on the notched
    /// stand-in and the neutral backdrop the pill snapshots use.
    private static func renderOnboarding(
        _ dir: URL,
        name: String,
        state: AppState,
        orbTime: Double? = nil,
        keyForm: (key: HotkeyManager.HotkeyOption, holdToTalk: Bool)? = nil,
        model: () -> NotchOnboardingModel
    ) {
        let layout = NotchOnboardingLayout()
        let geometry = snapshotNotch
        // Size the stand-in panel exactly as the real one, so a layout change
        // can't silently clip the snapshot.
        let panel = layout.panelSize(for: geometry)
        let view = ZStack(alignment: .top) {
            Color(white: 0.28)
            NotchOnboardingView(
                model: model(), state: state, geometry: geometry, layout: layout, orbTime: orbTime, keyForm: keyForm)
                .frame(width: panel.width, height: panel.height, alignment: .top)
        }
        .frame(width: panel.width + 92, height: panel.height + 60)
        render(view, to: dir.appendingPathComponent("\(name).png"))
    }

    /// Every cue frame and settled state onboarding can draw without the key
    /// panel. Each cue is pinned on a fixed clock; the orb draws `0.6 + elapsed`.
    private static func renderOnboardingCues(_ dir: URL, state: AppState) {
        let clock = OnboardingClock.fixed(1_000)
        func ms(_ seconds: TimeInterval) -> String { String(format: "t%04d", Int((seconds * 1000).rounded())) }

        // The first-launch opening, from T0. 3,160 and 3,340 are extra looks at
        // the fold on its way into the swap.
        for t in [0, 0.26, 0.7, 1.24, 2.0, 2.4, 2.9, 3.16, 3.2, 3.34, 3.56, 3.6, 3.74, 4.02, 4.1] {
            renderOpening(dir, name: "onboarding-0-opening-\(ms(t))", state: state, t: t)
        }
        // A click 1,240 ms in, when the orb has gathered; frames from the click.
        let skipAt = 1.24
        for t in [0, 0.125, 0.25, 0.29, 0.43, 0.71] {
            renderOpening(dir, name: "onboarding-0-skipped-\(ms(t))", state: state, t: skipAt + t, skipAt: skipAt)
        }
        // The still version: the hold frame, then the band at rest after the fade.
        let still = OnboardingMotionPolicy.resolve(reduceMotion: true, lowPower: false, thermal: .nominal, voiceOver: false)
        renderOpening(dir, name: "onboarding-0-still-t1000", state: state, t: 1, policy: still)
        renderOpening(dir, name: "onboarding-0-still-t2600", state: state, t: 2.6, policy: still)
        // Under VoiceOver there is no stage: the band at rest at once.
        renderOnboarding(dir, name: "onboarding-0-voiceover", state: state) {
            .snapshot(step: .microphone, clock: clock)
        }

        // Skip to band: no stage (no screen for it), microphone on. The band and
        // its orb gather in, no dip. A replay plays the stage, like the launch.
        for t in [0, 0.27, 0.54] {
            renderOnboarding(dir, name: "onboarding-1-skip-to-band-\(ms(t))", state: state, orbTime: 0.6 + t) {
                let model = NotchOnboardingModel.snapshot(
                    step: .microphone, micGranted: true, micGrantedOnEntry: true, clock: clock)
                model.pinReveal(at: t)
                return model
            }
        }

        // Microphone to Typing, after a heard voice: the bloom leaves with the old copy.
        for t in [0, 0.07, 0.14, 0.25, 0.5, 0.7] {
            renderOnboarding(dir, name: "onboarding-2-from-mic-\(ms(t))", state: state, orbTime: 0.6 + t) {
                let model = NotchOnboardingModel.snapshot(
                    step: .accessibility, micGranted: true, heardVoice: true, clock: clock)
                model.pinChange(from: .micHeard(.movingOn), previousFigure: .listening, at: t)
                return model
            }
        }
        // Start with your Mac to Ready: the figure stays listening, so no dip.
        for t in [0, 0.25, 0.5] {
            renderOnboarding(dir, name: "onboarding-4-from-login-\(ms(t))", state: state, orbTime: 0.6 + t) {
                let model = NotchOnboardingModel.snapshot(
                    step: .ready, micGranted: true, accessibilityGranted: true, launchAtLoginEnabled: true,
                    clock: clock)
                model.pinChange(from: .loginOn(.movingOn), previousFigure: .listening, at: t)
                return model
            }
        }
        // A grant: signal for Typing (the figure changes, so it dips), ember for Heard.
        for t in [0, 0.14, 0.36, 0.56] {
            renderOnboarding(dir, name: "onboarding-2-grant-\(ms(t))", state: state, orbTime: 0.6 + t) {
                let model = NotchOnboardingModel.snapshot(
                    step: .accessibility, micGranted: true, accessibilityGranted: true, clock: clock)
                model.pinChange(from: .typingAsk, previousFigure: .thinking, at: t)
                return model
            }
        }
        for t in [0.14, 0.56] {
            renderOnboarding(dir, name: "onboarding-1-heard-\(ms(t))", state: state, orbTime: 0.6 + t) {
                let model = NotchOnboardingModel.snapshot(
                    step: .microphone, micGranted: true, heardVoice: true, clock: clock)
                model.pinChange(from: .micWaiting, previousFigure: .listening, at: t)
                return model
            }
        }
        // Done: the content fades, then the band folds into the notch.
        for t in [0, 0.1, 0.2, 0.4] {
            renderOnboarding(dir, name: "onboarding-4-outro-\(ms(t))", state: state, orbTime: 0.6 + t) {
                let model = NotchOnboardingModel.snapshot(
                    step: .ready, micGranted: true, accessibilityGranted: true, launchAtLoginEnabled: true,
                    clock: clock)
                model.pinOutro(at: t)
                return model
            }
        }

        // Settled states inside the beats, and every Ready cell.
        renderOnboarding(dir, name: "onboarding-1-prompt-up", state: state) {
            .snapshot(step: .microphone, requestingMic: true)
        }
        renderOnboarding(dir, name: "onboarding-1-mic-on", state: state) {
            .snapshot(step: .microphone, micGranted: true, micGrantedOnEntry: true)
        }
        renderOnboarding(dir, name: "onboarding-1-mic-denied", state: state) {
            .snapshot(step: .microphone, micDenied: true)
        }
        renderOnboarding(dir, name: "onboarding-1-waiting-still", state: state) {
            let model = NotchOnboardingModel.snapshot(step: .microphone, micGranted: true, micCheckRunning: true)
            model.pinPolicy(still)
            return model
        }
        renderOnboarding(dir, name: "onboarding-2-typing-granted", state: state) {
            .snapshot(step: .accessibility, micGranted: true, accessibilityGranted: true)
        }
        renderOnboarding(dir, name: "onboarding-3-login-on", state: state) {
            .snapshot(step: .openAtLogin, micGranted: true, accessibilityGranted: true, launchAtLoginEnabled: true)
        }
        let cells: [(String, EngineStatus, PermissionsManager.MicStatus, Bool, Bool)] = [
            ("ready", .ready, .granted, true, false),
            ("ready-assistant", .ready, .granted, true, true),
            ("typing-off", .ready, .granted, false, false),
            ("mic-not-asked", .ready, .notDetermined, true, false),
            ("mic-denied", .ready, .denied, true, false),
            ("downloading", .downloading(percent: 42), .granted, true, false),
            ("preparing", .preparing, .granted, true, false),
            ("loading-typing-off", .preparing, .granted, false, false),
            ("loading-mic-not-asked", .downloading(percent: 42), .notDetermined, true, false),
            ("loading-mic-denied", .preparing, .denied, true, false),
            ("failed", .failed, .granted, true, false),
        ]
        for (name, engine, mic, typing, assistant) in cells {
            renderOnboarding(dir, name: "onboarding-4-ready-\(name)", state: state) {
                .snapshot(
                    step: .ready, micGranted: mic == .granted, micDenied: mic == .denied,
                    accessibilityGranted: typing, launchAtLoginEnabled: true, showsAssistantLine: assistant,
                    engineStatus: { engine })
            }
        }
    }

    /// The cues that need the key panel's state: where the keyboard is, the
    /// top-bar line, Back, the waits, focus, and each push-to-talk key's name.
    /// Unless a name says "not-key", the band has the keyboard.
    private static func renderOnboardingKeyCues(_ dir: URL, state: AppState) {
        let clock = OnboardingClock.fixed(1_000)

        // Beat 1: no voice for about 8 s, and a mic check that could not start.
        renderOnboarding(dir, name: "onboarding-1-still-silent", state: state) {
            .snapshot(step: .microphone, micGranted: true, micStillSilent: true)
        }
        renderOnboarding(dir, name: "onboarding-1-mic-failed", state: state) {
            .snapshot(step: .microphone, micGranted: true, micCheckFailed: true)
        }
        // Beat 2: asked, back from System Settings, still not trusted.
        renderOnboarding(dir, name: "onboarding-2-typing-still-off", state: state) {
            .snapshot(step: .accessibility, micGranted: true, typingStillOff: true)
        }

        // Back: to "Heard, after Back" and to "Granted, after Back", 250 ms in
        // and at rest. Neither draws a bloom.
        renderOnboarding(dir, name: "onboarding-1-back-heard-t0250", state: state, orbTime: 0.85) {
            let model = NotchOnboardingModel.snapshot(
                step: .microphone, micGranted: true, heardVoice: true, clock: clock)
            model.pinBack()
            model.pinChange(from: .typingAsk, previousFigure: .thinking, at: 0.25, backward: true)
            return model
        }
        renderOnboarding(dir, name: "onboarding-2-back-granted-t0250", state: state, orbTime: 0.85) {
            let model = NotchOnboardingModel.snapshot(
                step: .accessibility, micGranted: true, accessibilityGranted: true, clock: clock)
            model.pinBack()
            model.pinChange(from: .loginAsk, previousFigure: .thinking, at: 0.25, backward: true)
            return model
        }
        renderOnboarding(dir, name: "onboarding-1-heard-after-back", state: state) {
            let model = NotchOnboardingModel.snapshot(step: .microphone, micGranted: true, heardVoice: true)
            model.pinBack()
            return model
        }
        renderOnboarding(dir, name: "onboarding-2-granted-after-back", state: state) {
            let model = NotchOnboardingModel.snapshot(step: .accessibility, micGranted: true, accessibilityGranted: true)
            model.pinBack()
            return model
        }

        // A done beat three ways: moving on (with and without the keyboard),
        // after a cancel with Continue, and with the app not active.
        renderOnboarding(dir, name: "onboarding-2-typing-granted-not-key", state: state) {
            .snapshot(step: .accessibility, micGranted: true, accessibilityGranted: true, panelIsKey: false)
        }
        renderOnboarding(dir, name: "onboarding-2-typing-granted-continue", state: state) {
            let model = NotchOnboardingModel.snapshot(step: .accessibility, micGranted: true, accessibilityGranted: true)
            model.pinCancel(.interaction, appActive: true)
            return model
        }
        renderOnboarding(dir, name: "onboarding-2-typing-granted-paused", state: state) {
            let model = NotchOnboardingModel.snapshot(
                step: .accessibility, micGranted: true, accessibilityGranted: true, panelIsKey: false)
            model.pinCancel(.appInactive, appActive: false)
            return model
        }

        // The top-bar line: beats 1 to 3 without the keyboard, the nudge with
        // and without it, and the Ready microphone nudges.
        renderOnboarding(dir, name: "onboarding-2-not-key", state: state) {
            .snapshot(step: .accessibility, micGranted: true, panelIsKey: false)
        }
        for (name, key) in [("key", true), ("not-key", false)] {
            renderOnboarding(dir, name: "onboarding-2-nudge-\(name)", state: state) {
                let model = NotchOnboardingModel.snapshot(step: .accessibility, micGranted: true, panelIsKey: key)
                model.pinNudge()
                return model
            }
        }
        for (name, mic) in [("mic-not-asked", PermissionsManager.MicStatus.notDetermined), ("mic-denied", .denied)] {
            renderOnboarding(dir, name: "onboarding-4-nudge-\(name)", state: state) {
                let model = NotchOnboardingModel.snapshot(
                    step: .ready, micGranted: mic == .granted, micDenied: mic == .denied, accessibilityGranted: true,
                    launchAtLoginEnabled: true)
                model.pinNudge()
                return model
            }
        }

        // Focus: on Not now, and on the main (ember) button, with its 2 pt gap.
        for (name, action) in [("not-now", OnboardingAction.second), ("main", .main)] {
            renderOnboarding(dir, name: "onboarding-2-focus-\(name)", state: state) {
                .snapshot(step: .accessibility, micGranted: true, focusedAction: action)
            }
        }

        // Each push-to-talk key's name: the Microphone ask (the first-use form)
        // and Ready without the keyboard (the top-bar line names the key), then
        // once in the press form.
        for key in HotkeyManager.HotkeyOption.allCases {
            renderOnboarding(dir, name: "onboarding-keys-\(key.rawValue)-mic-ask", state: state, keyForm: (key, true)) {
                .snapshot(step: .microphone)
            }
            renderOnboarding(dir, name: "onboarding-keys-\(key.rawValue)-ready", state: state, keyForm: (key, true)) {
                .snapshot(
                    step: .ready, micGranted: true, accessibilityGranted: true, launchAtLoginEnabled: true,
                    panelIsKey: false)
            }
        }
        renderOnboarding(dir, name: "onboarding-keys-press-mic-ask", state: state, keyForm: (.rightOption, false)) {
            .snapshot(step: .microphone)
        }
        renderOnboarding(dir, name: "onboarding-keys-press-ready", state: state, keyForm: (.rightOption, false)) {
            .snapshot(
                step: .ready, micGranted: true, accessibilityGranted: true, launchAtLoginEnabled: true, panelIsKey: false)
        }
    }

    /// The opening `t` seconds after T0 as the screen shows it: the stage panel,
    /// and from the swap the band panel over it. Both are top-centred, as the
    /// two real panels are on the display.
    private static func renderOpening(
        _ dir: URL, name: String, state: AppState, t: TimeInterval, skipAt: TimeInterval? = nil,
        policy: OnboardingMotionPolicy = .resolve(reduceMotion: false, lowPower: false, thermal: .nominal, voiceOver: false)
    ) {
        let layout = NotchOnboardingLayout()
        let geometry = snapshotNotch
        let model = NotchOnboardingModel.snapshot(step: .microphone, clock: .fixed(1_000))
        model.pinPolicy(policy)
        model.pinOpening(at: t, skipAt: skipAt)
        let full = policy.layers == .full
        let swap = skipAt.map { $0 + (full ? OpeningTimeline.skipBlend : 0) }
            ?? (full ? OpeningTimeline.swapAt : OpeningTimeline.stillSwapAt)
        let stageOut = swap + (full ? OpeningTimeline.stageOutDelay : OpeningTimeline.stillFade)
        let stage = layout.stagePanelSize(for: geometry)
        let band = layout.panelSize(for: geometry)
        let view = ZStack(alignment: .top) {
            Color(white: 0.28)
            if t < stageOut {
                OnboardingStageView(model: model, geometry: geometry, layout: layout, orbTime: 0.6 + t)
                    .frame(width: stage.width, height: stage.height, alignment: .top)
            }
            if t >= swap {
                NotchOnboardingView(model: model, state: state, geometry: geometry, layout: layout, orbTime: 0.6 + t)
                    .frame(width: band.width, height: band.height, alignment: .top)
            }
        }
        .frame(width: stage.width + 92, height: stage.height + 60)
        render(view, to: dir.appendingPathComponent("\(name).png"))
    }

    /// A stand-in for the hardware every user actually has: the built-in Retina
    /// display's measured notch (`safeAreaInsets.top = 37.5`, 208pt housing on a
    /// 1710pt-wide screen).
    ///
    /// The pill snapshots used to render with `.none`, which has **no notch** — so
    /// the camera dead-zone, the menu-bar row, and the screen-width clamp were all
    /// absent from every snapshot, i.e. the harness was silently checking a layout
    /// no user sees. The width clamp makes these images wide; that is the real
    /// surface width.
    private static let snapshotNotch = NotchGeometry(
        notchWidth: 208, notchHeight: 37.5, screenWidth: 1710, screenHeight: 1107
    )

    /// The one instant every notch render is drawn at: 10:30 on a Friday morning, so
    /// the mock day has a finished stand-up behind it, a meeting six minutes ahead and
    /// a dinner still to come, whatever hour the renderer runs.
    ///
    /// It is pinned into `AppClock` for the length of each `pill-*` and
    /// `quick-actions*` render (`renderPill`, `renderQuickActions`), because the
    /// notch's banner windows and countdowns read that clock, not `Date()`. Two runs
    /// then write the same bytes, which is what lets a later change be compared with
    /// these files. Built from local calendar parts, so the text on screen
    /// ("10:36 AM") does not depend on the Mac's time zone.
    ///
    /// The settings panels are not on it: their views read the system clock, so they
    /// are still seeded from `AppClock.now` while it is unpinned, which is the real
    /// time. A fixed past date would age every reminder on them as the weeks pass.
    private static let snapshotNow = Calendar.current.date(
        from: DateComponents(year: 2026, month: 12, day: 4, hour: 10, minute: 30))!

    /// Render the notch pill in a single state onto a neutral backdrop.
    /// Render the hover quick-actions band on the same stand-in bezel the pill and
    /// onboarding snapshots use, sized exactly as the real panel so a layout change
    /// can't silently clip it.
    private static func renderQuickActions(_ dir: URL, name: String, state: AppState,
                                           tab: NotchQuickActionsTab = .today) {
        AppClock.pinned = snapshotNow
        defer { AppClock.pinned = nil }
        let layout = NotchQuickActionsLayout()
        let geometry = snapshotNotch
        let model = NotchQuickActionsModel(state: state, persistsTab: false)
        seedNotchFeed(model.feed, pinned: state.connectorStore.pinnedToNotch)
        model.select(tab)
        let panel = layout.panelSize(for: geometry, rows: model.visibleRowCount,
                                     captioned: model.isCaptioned)
        let view = ZStack(alignment: .top) {
            Color(white: 0.28)
            NotchQuickActionsView(
                model: model,
                geometry: geometry,
                layout: layout
            )
            .frame(width: panel.width, height: panel.height, alignment: .top)
        }
        .frame(width: panel.width + 92, height: panel.height + 60)
        render(view, to: dir.appendingPathComponent("\(name).png"))
    }

    /// What the pinned tabs hold in the renderer, which has no network: an inbox
    /// with unread mail, a Slack read (recent, so no badge), and a calendar day.
    private static func seedNotchFeed(_ feed: NotchConnectorFeed, pinned: [ConnectorInstance]) {
        let now = snapshotNow
        // Relative to now, so the rows are still ahead whenever the renderer runs.
        func inMinutes(_ minutes: Double) -> Date { now.addingTimeInterval(minutes * 60) }
        for instance in pinned {
            switch instance.kind {
            case .gmail:
                feed.seed(instance.id, .items([
                    ConnectorItem(id: "m1", title: "Q4 pricing review", detail: "Priya Shah <priya@acme.com>",
                                  timestamp: now.addingTimeInterval(-1_500), url: "https://mail.google.com/", isUnread: true),
                    ConnectorItem(id: "m2", title: "Invoice #2231 for September", detail: "Vercel <billing@vercel.com>",
                                  timestamp: now.addingTimeInterval(-5_400), url: "https://mail.google.com/", isUnread: true),
                    ConnectorItem(id: "m3", title: "Re: Seat expansion for the sales team", detail: "Arjun Rao <arjun@acme.com>",
                                  timestamp: now.addingTimeInterval(-9_000), url: "https://mail.google.com/", isUnread: true),
                    ConnectorItem(id: "m4", title: "[corkkam/whisper] PR #23 merged", detail: "GitHub <noreply@github.com>",
                                  timestamp: now.addingTimeInterval(-90_000), url: "https://mail.google.com/"),
                ]))
            case .slack:
                feed.seed(instance.id, .items([
                    ConnectorItem(id: "s1", title: "can you ship 1.2.1 today?", detail: "#release · Rahul",
                                  timestamp: now.addingTimeInterval(-700)),
                    ConnectorItem(id: "s2", title: "Beta build crashes on launch for me", detail: "#bugs · Neha",
                                  timestamp: now.addingTimeInterval(-2_400)),
                    ConnectorItem(id: "s3", title: "Standup notes posted", detail: "#team · Standup bot",
                                  timestamp: now.addingTimeInterval(-4_200)),
                ]))
            default:
                feed.seed(instance.id, .events([
                    DayEvent(id: "e1", title: "Design sync", start: inMinutes(20), end: inMinutes(50), isAllDay: false,
                             calendarTitle: "Work", sourceTitle: "Google", instanceLabel: instance.displayLabel,
                             joinURL: URL(string: "https://meet.google.com/abc-defg-hij")),
                    DayEvent(id: "e2", title: "Investor call", start: inMinutes(65), end: inMinutes(95), isAllDay: false,
                             calendarTitle: "Work", sourceTitle: "Google", instanceLabel: instance.displayLabel),
                ]))
            }
        }
    }

    /// A believable turn for the session-view snapshot, built from real wire frames
    /// so the render exercises the same reducer the app does.
    private static var sessionTranscriptEvents: [KunaiWire.Event] {
        let json = [
            #"{"seq":1,"t":"user","text":"Fix the flaky audio route test, and clear the build first."}"#,
            #"{"seq":2,"t":"assistant","blocks":[{"type":"tool_use","id":"t1","name":"Bash"}]}"#,
            #"{"seq":3,"t":"permission","request_id":"r1","tool_use_id":"t1","tool_name":"Bash","input":{"command":"rm -rf build/"}}"#,
            #"{"seq":4,"t":"permission_resolved","request_id":"r1","tool_use_id":"t1","behavior":"allow"}"#,
            #"{"seq":5,"t":"assistant","blocks":[{"type":"tool_use","id":"t2","name":"Edit"}]}"#,
            #"{"seq":6,"t":"permission","request_id":"r2","tool_use_id":"t2","tool_name":"Edit","input":{"file_path":"/x/Sources/UI/NotchGlow.swift"}}"#,
            #"{"seq":7,"t":"tool_result","tool_use_id":"t2"}"#,
            #"{"seq":8,"t":"assistant","blocks":[{"type":"text","text":"Cleared the build and rewrote the route assertion."}]}"#,
        ]
        return json.compactMap {
            try? JSONDecoder().decode(KunaiWire.Event.self, from: Data($0.utf8))
        }
    }

    /// The Dictation card (`RecordingSettingsView`) in each state of the Globe-key tap:
    /// holding the key (one quiet line), and not (Accessibility off, or macOS refused
    /// the tap), where the warning box shows. Only the status differs between renders,
    /// and nothing here creates a tap.
    private static func renderRecordingTap(_ dir: URL, viewModel: DictationViewModel) {
        let states: [(String, FnKeyTapStatus)] = [
            ("tap-live", .live), ("tap-not-live", .needsAccessibility), ("tap-failed", .failed),
        ]
        for (name, status) in states {
            let tapState = AppState()
            seedMockData(tapState)
            tapState.fnKeyTapStatus = status
            render(
                RecordingSettingsView(viewModel: viewModel, state: tapState)
                    .frame(width: 680, alignment: .leading)
                    .padding(.horizontal, 44)
                    .padding(.vertical, 40)
                    .frame(width: 768, alignment: .topLeading)
                    .background(WarmBackground()),
                to: dir.appendingPathComponent("panel-recording-\(name).png"))
        }
    }

    /// The Meetings page mid-meeting: the Stop control, the live-window control and the
    /// seeded earlier meeting.
    private static func renderMeetingsRecording(_ dir: URL, viewModel: DictationViewModel) {
        let recording = AppState()
        seedMockData(recording)
        let session = MeetingSession(
            call: DetectedCall(name: "Google Meet", bundleFamily: "com.google.Chrome",
                               calendarTitle: "Weekly sync"),
            now: AppClock.now.addingTimeInterval(-14 * 60))
        recording.meetings.seedSessionForSnapshot(session)
        render(
            detailContainer(section: .meetings, viewModel: viewModel, state: recording),
            to: dir.appendingPathComponent("panel-meetings-recording.png"))
        session.discardForTermination()  // removes the temp folder its recorder made
    }

    /// The Meetings page with its list: day groups, each state chip, the empty page, a search
    /// that finds a word in the transcript, one that finds nothing, and the two edges of its width
    /// (540 pt, the narrowest the main window gives the page, and 700). Dates are relative to the render, so "Today" and "Yesterday" stay true.
    private static func renderMeetingsList(_ dir: URL) {
        let state = AppState()
        state.notesStore.persistenceEnabled = false
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        func filed(_ daysAgo: Int, _ hour: Double) -> Date {
            calendar.date(byAdding: .day, value: -daysAgo, to: today)!.addingTimeInterval(hour * 3600)
        }
        let transcript = [
            "[00:14] Others: Morning. Quick agenda: the beta numbers, then the pricing page.",
            "[12:31] You: One more thing on the annual plan. Do we offer a discount at launch?",
        ].joined(separator: "\n\n")
        @discardableResult
        func meeting(_ title: String, daysAgo: Int, hour: Double, minutes: Int = 31, body: String,
                     recorded: Bool = true) -> Note {
            let note = Note(
                title: title, body: body, createdAt: filed(daysAgo, hour),
                transcript: recorded ? transcript : nil,
                audio: recorded ? NoteAudio(fileName: "mock-list.m4a", durationMs: minutes * 60_000) : nil,
                colorIndex: 1)
            state.notesStore.upsertNote(note)
            return note
        }
        meeting("Design review", daysAgo: 0, hour: 11, body: """
            ## Summary
            The team reviewed the beta numbers and moved the pricing page launch to Friday.

            ## Action items
            - [ ] Priya: send the pricing copy by Wednesday
            - [ ] Check the crash rate before the call
            - [x] Book the room

            \(MeetingNotesGenerator.notesFooter)
            """)
        let writing = meeting("Weekly sync", daysAgo: 0, hour: 9.5, minutes: 24, body: MeetingNotesGenerator.writingNotice)
        state.meetings.seedSummaryForSnapshot(noteID: writing.id, writing: .init(index: 2, total: 7), isWriting: true)
        meeting("Customer call", daysAgo: 1, hour: 16, minutes: 45, body: MeetingNotesGenerator.noModelNotice)
        meeting("Roadmap call", daysAgo: 1, hour: 10, minutes: 52, body: MeetingNotesGenerator.notesFailedBody(
            ownNotes: "", warning: nil, hasAudio: true))
        meeting("Standup", daysAgo: 3, hour: 9, minutes: 12, body: """
            ## Summary
            The team is on track for the beta, and one person is out on Friday.

            ## Action items
            - [ ] Confirm who covers support on Friday

            \(MeetingNotesGenerator.notesFooter)
            """, recorded: false)
        meeting("Launch retro", daysAgo: 400, hour: 14, minutes: 38, body: MeetingNotesGenerator.shortTranscriptBody(
            ownNotes: "", hasAudio: true))

        func page(_ state: AppState, width: CGFloat, query: String = "") -> some View {
            MeetingsSettingsView(state: state, query: query, modelInstalled: true)
                .frame(width: width, alignment: .topLeading)
                .padding(40)
                .frame(width: width + 80, alignment: .topLeading)
                .background(WarmBackground())
        }
        let out = { (name: String) in dir.appendingPathComponent("meetings-\(name).png") }
        render(page(state, width: 700), to: out("list"))
        render(page(state, width: 540), to: out("list-narrow"))
        render(page(state, width: 700, query: "annual plan"), to: out("search"))
        render(page(state, width: 700, query: "zebra"), to: out("search-none"))

        let empty = AppState()
        empty.notesStore.persistenceEnabled = false
        render(page(empty, width: 700), to: out("empty"))

        // Recording with no meeting yet, and with the list below.
        let session = MeetingSession(
            call: DetectedCall(name: "Google Meet", bundleFamily: "com.google.Chrome", calendarTitle: "Weekly sync"),
            now: Date().addingTimeInterval(-14 * 60))
        empty.meetings.seedSessionForSnapshot(session)
        render(page(empty, width: 700), to: out("empty-recording"))
        session.discardForTermination()  // removes the temp folder its recorder made
    }

    /// The meeting view in the main window: a written note with the warning, its transcript tab with
    /// the player, a summary that is writing, one with no assistant model, one that failed, a note
    /// recorded on another Mac, and the two edges of its width (400 and 780 pt).
    private static func renderMeetingView(_ dir: URL) {
        let state = AppState()
        state.notesStore.persistenceEnabled = false
        let filed = Date(timeIntervalSince1970: 1_796_292_000)  // Thu 3 Dec 2026, 10:33 UTC
        let transcript = [
            "[00:14] Others: Morning. Quick agenda: the beta numbers, then the pricing page.",
            "[00:31] You: Sounds good. Beta first.",
            "[00:52] Others: We have 212 active installs, up from 180 last week. Crash rate is flat.",
            "[01:15] You: Great. Can we move the pricing page launch to Friday?",
            "[01:36] Others: Friday works. Priya will send the copy by Wednesday.",
            "[12:31] You: One more thing on the annual plan. Do we offer a discount at launch?",
            "[12:58] Others: Not at launch. We can look at it in January once we have the first renewals.",
            "[30:12] You: Thanks everyone. Talk on Friday.",
        ].joined(separator: "\n\n")
        func meeting(_ title: String, body: String, transcript: String? = transcript,
                     audio: NoteAudio? = NoteAudio(fileName: "mock-view.m4a", durationMs: 1_860_000)) -> Note {
            let note = Note(title: title, body: body, createdAt: filed, transcript: transcript, audio: audio, colorIndex: 1)
            state.notesStore.upsertNote(note)
            return note
        }
        let written = meeting("Design review", body: """
            \(MeetingNotesGenerator.lowConfidenceNotice)

            ## Summary
            The team reviewed the beta numbers and agreed to move the pricing page launch to Friday.

            ## Decisions
            - Pricing page launch moves to Friday.

            ## Action items
            - [ ] Priya: send the pricing copy by Wednesday
            - [x] Check the crash rate before the call

            ## Key points
            - Beta is at 212 active installs, up from 180 last week.
            - Crash rate is flat.

            \(MeetingNotesGenerator.notesFooter)

            ## My notes
            Ask about the annual plan discount.
            """)
        let writing = meeting("Weekly sync", body: MeetingNotesGenerator.writingNotice)
        state.meetings.seedSummaryForSnapshot(
            noteID: writing.id, writing: .init(index: 2, total: 7), isWriting: true)
        let noModel = meeting("Customer call", body: MeetingNotesGenerator.noModelNotice)
        let failed = meeting("Roadmap call", body: MeetingNotesGenerator.notesFailedBody(
            ownNotes: "", warning: nil, hasAudio: true))
        state.meetings.seedSummaryForSnapshot(noteID: failed.id, notice: MeetingController.rewriteFailedNotice)
        let elsewhere = meeting("Standup", body: """
            ## Summary
            The team is on track for the beta.

            \(MeetingNotesGenerator.notesFooter)
            """, transcript: nil, audio: nil)

        func view(_ note: Note, width: CGFloat, tab: MeetingNoteView.Tab = .summary,
                  modelInstalled: Bool = true) -> some View {
            MeetingNoteView(noteID: note.id, state: state, onBack: {}, tab: tab, modelInstalled: modelInstalled)
                .padding(40)
                .frame(width: width + 80, alignment: .topLeading)
                .background(WarmBackground())
        }
        let out = { (name: String) in dir.appendingPathComponent("meeting-view-\(name).png") }
        render(view(written, width: 780), to: out("summary"))
        render(view(written, width: 400), to: out("narrow"))
        render(view(written, width: 780, tab: .transcript), to: out("transcript"))
        render(view(written, width: 400, tab: .transcript), to: out("transcript-narrow"))
        render(view(writing, width: 780), to: out("writing"))
        render(view(noModel, width: 780, modelInstalled: false), to: out("no-model"))
        render(view(failed, width: 780), to: out("failed"))
        render(view(elsewhere, width: 780, tab: .transcript), to: out("elsewhere-transcript"))
        render(view(elsewhere, width: 780), to: out("elsewhere"))
    }

    /// The floating live-notes window mid-meeting.
    private static func renderMeetingLive(_ dir: URL) {
        let controller = MeetingController()
        let session = MeetingSession(
            call: DetectedCall(name: "Google Meet", bundleFamily: "com.google.Chrome",
                               calendarTitle: "Weekly sync"),
            now: AppClock.now.addingTimeInterval(-14 * 60))
        session.seedForSnapshot(
            lines: [
                (.others, 14_000, "Morning. Quick agenda: the beta numbers, then the pricing page."),
                (.me, 31_000, "Sounds good. Beta first."),
                (.others, 52_000, "We have 212 active installs, up from 180 last week. Crash rate is flat."),
                (.me, 75_000, "Great. Can we move the pricing page launch to Friday?"),
                (.others, 96_000, "Friday works. Priya will send the copy by Wednesday."),
            ],
            liveNotes: ["- Beta at 212 active installs, up from 180\n- Crash rate flat",
                        "- Pricing page launch moves to Friday\n- Priya sends copy by Wednesday"],
            ownNotes: "Ask about annual plan discount")
        controller.seedSessionForSnapshot(session)
        let view = MeetingLiveView(controller: controller)
            .frame(width: 720, height: 480)
        render(view, to: dir.appendingPathComponent("meeting-live.png"))
        session.discardForTermination()  // removes the temp folder its recorder made

        // The first seconds of a call: nothing said yet, the call tap not yet heard.
        let quiet = MeetingSession(
            call: DetectedCall(name: "Slack huddle", bundleFamily: "com.tinyspeck.slackmacgap",
                               calendarTitle: nil),
            now: AppClock.now.addingTimeInterval(-20))
        let quietController = MeetingController()
        quietController.seedSessionForSnapshot(quiet)
        render(MeetingLiveView(controller: quietController).frame(width: 720, height: 480),
               to: dir.appendingPathComponent("meeting-live-waiting.png"))
        quiet.discardForTermination()
    }

    /// The endpoint section before and after consent, and the consent sheet. Drawn from
    /// a constant binding, so no mock endpoint is written into this process's defaults;
    /// the mock key goes to the in-memory store `seedMockData` switched to.
    /// What a person who is not signed in meets (owner decision D2, 2026-11-27): the
    /// account popup's signed-out card, the account pages' sign-in panel on its
    /// own and inside the window, and the window's sidebar row.
    private static func renderSignedOut(_ dir: URL, viewModel: DictationViewModel) {
        let card = AccountSignedOutCard(updateVersion: nil)
            .background(Theme.surface)
            .padding(20)
            .background(Color(white: 0.9))
        render(card, to: dir.appendingPathComponent("panel-account-popover-signed-out.png"))

        for section in [SettingsSection.notes, .meetings, .connectors, .insights] {
            render(
                detailContainer(section: section, viewModel: viewModel, state: viewModel.state, signedOut: true),
                to: dir.appendingPathComponent("panel-signed-out-\(section.rawValue).png"))
        }

        // The window itself, on a state that is not signed in, so the sidebar row
        // and the panel are seen together.
        let signedOut = AppState()
        seedMockData(signedOut)
        signedOut.accountSignedIn = false
        render(
            SettingsView(viewModel: viewModel, state: signedOut, initialSection: .notes)
                .frame(width: 1100, height: 700),
            to: dir.appendingPathComponent("window-signed-out-notes.png"))
        // Dictation's own settings open with no account.
        render(
            SettingsView(viewModel: viewModel, state: signedOut, initialSection: .settings)
                .frame(width: 900, height: 700),
            to: dir.appendingPathComponent("window-signed-out-settings.png"))
    }

    private static func renderAgentEndpoint(_ dir: URL) {
        var endpoint = AgentEndpoint(api: .anthropic,
                                     url: "https://api.anthropic.com/v1/messages",
                                     model: "claude-opus-5-5")
        func section(_ value: AgentEndpoint) -> some View {
            AgentEndpointSettingsSection(endpoint: .constant(value))
                .frame(width: 680, alignment: .leading)
                .padding(.horizontal, 44)
                .padding(.vertical, 40)
                .background(WarmBackground())
        }
        render(section(endpoint), to: dir.appendingPathComponent("panel-agent-endpoint.png"))
        endpoint.consentedTo = endpoint.consentKey
        AgentEndpoint.setAPIKey("snapshot-mock-key")
        render(section(endpoint), to: dir.appendingPathComponent("panel-agent-endpoint-allowed.png"))
        AgentEndpoint.setAPIKey(nil)
        render(
            AgentEndpointConsentSheet(host: endpoint.host, onAllow: {}, onCancel: {})
                .padding(20)
                .background(Color(white: 0.9)),
            to: dir.appendingPathComponent("sheet-agent-endpoint-consent.png"))
    }

    /// The Crew console, one render for each state of its Stage, in the same chrome as a
    /// section's panel but at the 1100 pt measure the real window gives the page. The console
    /// reads files, runs the kit and polls, so none of that starts here: each state is seeded
    /// through `seedCrewConsole`, and the view reads only what was seeded.
    private static func renderCrewConsole(_ dir: URL, viewModel: DictationViewModel) {
        // The foreign STOP line reads the clock. Pin it for that one shot, so two runs write the same bytes.
        defer { AppClock.pinned = nil }
        let draft = "Review the settings page and add a toggle"
        let shots: [(name: String, shot: CrewShot, width: CGFloat, open: Bool, draft: String)] = [
            ("setup", .setup, 1100, false, ""),
            ("setup-old-kit", .setupOldKit, 1100, false, ""),
            ("idle", .idle, 1100, false, draft),
            ("idle-no-reading", .idleNoReading, 1100, false, draft),
            ("idle-old-kit", .idleOldKit, 1100, false, draft),
            ("running", .running, 1100, false, "Then add a test for the warm start"),
            ("running-full", .runningFull, 1100, false, "Then add a test for the warm start"),
            ("running-narrow", .runningFull, 700, false, "Then add a test for the warm start"),
            ("external", .external, 1100, false, ""),
            ("deciding", .deciding, 1100, false, ""),
            ("deciding-open", .deciding, 1100, true, ""),
            ("deciding-multi", .decidingMulti, 1100, false, ""),
            ("deciding-held", .decidingHeld, 1100, false, ""),
            ("finished-changed", .finishedChanged, 1100, false, ""),
            ("finished-failed", .finishedFailed, 1100, false, ""),
            ("stopped", .stopped, 1100, false, draft),
            ("stopped-foreign", .stoppedForeign, 1100, false, draft),
            ("unpinned", .unpinned, 1100, false, draft),
            ("narrow", .idle, 700, false, draft),
            ("tasks-long", .tasksLong, 1100, false, draft),
        ]
        for (name, shot, width, open, text) in shots {
            let state = AppState()
            seedCrewConsole(state, shot)
            state.agents.crewConsole.drafts.draft = text
            AppClock.pinned = shot == .stoppedForeign ? snapshotNow : nil
            render(
                VStack(alignment: .leading, spacing: 26) {
                    VStack(alignment: .leading, spacing: 7) {
                        KickerLabel(SettingsSection.coding.kicker)
                        Text(SettingsSection.coding.title).font(Typography.largeTitle)
                            .tracking(Typography.largeTitleTracking).foregroundStyle(Theme.textPrimary)
                        Text(SettingsSection.coding.subtitle).font(Typography.body).foregroundStyle(Theme.textSecondary)
                    }
                    CrewConsoleView(state: state, console: state.agents.crewConsole, planOpenAtStart: open)
                }
                .frame(width: width, alignment: .leading)
                .padding(.horizontal, 44)
                .padding(.vertical, 40)
                .frame(width: width + 88, alignment: .topLeading)
                .background(WarmBackground()),
                to: dir.appendingPathComponent("panel-crew-\(name).png"))
        }
        // A stable or beta build with no Shed: the set-up page, never Shed's dead end.
        render(
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 7) {
                    KickerLabel(SettingsSection.coding.kicker)
                    Text(SettingsSection.coding.title).font(Typography.largeTitle)
                        .tracking(Typography.largeTitleTracking).foregroundStyle(Theme.textPrimary)
                    Text(SettingsSection.coding.subtitle).font(Typography.body).foregroundStyle(Theme.textSecondary)
                }
                CodingSetupView(state: AppState(), openAgentSettings: {})
            }
            .frame(width: 700, alignment: .leading)
            .padding(.horizontal, 44)
            .padding(.vertical, 40)
            .background(WarmBackground()),
            to: dir.appendingPathComponent("panel-coding-setup.png"))
    }

    private enum CrewShot {
        case setup, setupOldKit, idle, idleNoReading, idleOldKit, running, runningFull, external, deciding
        case decidingMulti, decidingHeld, finishedChanged, finishedFailed, stopped, tasksLong
        /// A STOP that the kit wrote (the owner's real one reads "account-pin"): no Resume button.
        case stoppedForeign
        /// A project whose `crew.json` names no login: the chip warns and the task box is locked.
        case unpinned
    }

    /// One state of the console: the team, the run, the history and the limits it would read.
    private static func seedCrewConsole(_ state: AppState, _ shot: CrewShot) {
        let project = "/Users/you/code/typing-sucks"
        let now = Date()
        let console = state.agents.crewConsole
        let runs = state.agents.crewRuns
        let day: TimeInterval = 86_400
        func face(_ name: String, _ role: AgentFaceRole, _ face: AgentFaceState,
                  group: String? = nil, detail: String? = nil) -> AgentRailItem {
            AgentRailItem(id: project + "/" + name.lowercased(),
                          identity: AgentFaceIdentity(name: name, role: role), state: face,
                          detail: detail, discussionGroup: group)
        }
        // A trace from marks: an agent, a kind, and the seconds after the start that it began and ended.
        func trace(from begin: Date, startKnown: Bool = true,
                   _ marks: [(String, CrewTrace.Kind, TimeInterval, TimeInterval?)]) -> CrewTrace {
            // In time order, as the events arrive, so a lane is ordered by its first mark.
            CrewTrace(start: startKnown ? begin : nil, marks: marks.sorted { $0.2 < $1.2 }.map {
                CrewTrace.Mark(agent: $0.0, kind: $0.1, at: begin.addingTimeInterval($0.2),
                               to: begin.addingTimeInterval($0.3 ?? $0.2))
            })
        }
        func team(lead: AgentFaceState, _ others: [AgentFaceState] = [.idle, .idle, .idle, .idle],
                  group: String? = nil) -> [AgentRailItem] {
            [face("Atlas", .lead, lead), face("Maya", .pm, others[0], group: group),
             face("Quinn", .qa, others[1], group: group), face("Iris", .design, others[2]),
             face("Pixel", .component, others[3])]
        }
        let planID = "t-20261127-2106-f851"
        let plan = CrewPlan(
            title: "Add retry to sync",
            goal: "Retry a failed sync with exponential back-off, capped at five tries.",
            files: ["Sources/Sync/SyncClient.swift", "Sources/Sync/Backoff.swift", "Tests/SyncClientTests.swift"],
            steps: ["Add a Backoff type", "Wrap the request in a retry loop", "Cap the tries at five",
                    "Cover the cap in a test", "Run the sync tests"],
            tests: ["swift test --filter SyncClientTests"],
            question: "Should a 429 retry, or only a 5xx?",
            gates: ["privacy"], advisers: ["Maya", "Quinn"])
        func record(_ object: [String: Any]) -> CrewRunRecord? {
            CrewRunRecord(data: (try? JSONSerialization.data(withJSONObject: ["v": 1].merging(object) { $1 })) ?? Data())
        }
        let changed = CrewTask(
            id: "t-20261203-0912-77aa", project: project, title: "Fix chord latency", state: .changed,
            at: now.addingTimeInterval(-3_000), costUSD: 1.24, runCount: 1, runID: "r-1", durationMs: 257_000,
            model: "opus", effort: "high", fiveHourDelta: 4,
            record: record([
                "task": "Fix chord latency",
                "result": "I warmed the model on launch and added a latency test. The first chord after launch now "
                    + "answers in 1.1 s, down from 4.3 s. All 212 tests pass.",
                "branch": "feature/chord-warm", "pr": "https://github.com/corkkam/whisper-master/pull/101",
                "files": [["path": "Sources/WhisperMaster/Input/ChordRouter.swift", "added": 34, "removed": 6],
                          ["path": "Tests/WhisperMasterTests/ChordTests.swift", "added": 21, "removed": 0],
                          ["path": "Sources/WhisperMaster/App/AppDelegate.swift", "added": 3, "removed": 1]],
                "untracked": 1,
            ]))
        let failed = CrewTask(
            id: "t-20261203-1004-0b3c", project: project, title: "Rename the settings tab", state: .error,
            at: now.addingTimeInterval(-600), costUSD: 2.03, runCount: 1, runID: "r-2", outcome: "error", durationMs: 412_000,
            model: "opus", effort: "high",
            record: record(["task": "Rename the settings tab",
                            "result": "The run ended with an error before it wrote a plan."]))
        // A plan that a terminal asked, so this app does not hold it: the second plan of the pager.
        let terminalPlanID = "t-20261127-2117-0226"
        let terminalPlan = CrewPlan(
            title: "Fix appcast text", goal: "Correct the release note text in the appcast for 1.4.1.",
            files: ["Resources/appcast.xml"], steps: ["Edit the text", "Run the release checks"],
            question: "Should the note name the fix or the feature?", gates: [], advisers: ["Maya"])
        func terminalTask(plan: CrewPlan?) -> CrewTask {
            CrewTask(id: terminalPlanID, project: project, title: "Fix appcast text", state: .waiting,
                     at: now.addingTimeInterval(-6 * day - 600), costUSD: 1.24, runCount: 1, needsYou: true, plan: plan)
        }
        let waiting = CrewTask(id: planID, project: project, title: "Add retry to sync", state: .waiting,
                               at: now.addingTimeInterval(-6 * day), costUSD: 0.45, runCount: 1, needsYou: true, plan: plan)
        let explained = CrewTask(id: "t-20261130-1500-91de", project: project, title: "Explain the rail", state: .noChange,
                                 at: now.addingTimeInterval(-3 * day), costUSD: 0.40, runCount: 1)
        var tasks = [changed, waiting, terminalTask(plan: shot == .decidingHeld ? terminalPlan : nil), explained]
        // One plan waits: no pager.
        if shot == .deciding { tasks.removeAll { $0.id == terminalPlanID } }
        if shot == .tasksLong {
            // A month of work: the list scrolls past 420 pt, and the 40 rows of `CrewHistory.rowLimit` stay inside the card.
            let titles = ["Fix chord latency", "Rename the settings tab", "Explain the rail", "Add retry to sync",
                          "Cut the model load time", "Write the sync tests", "Fix appcast text", "Tidy the meeting list"]
            var older: [CrewTask] = []
            for index in 0..<26 {
                let age: TimeInterval = Double(index + 1) * 0.9 * day
                let cost: Double = 0.4 + Double(index % 7) * 0.31
                let state: CrewTask.State = index % 5 == 3 ? .noChange : .changed
                older.append(CrewTask(
                    id: "t-202611-\(index)", project: project, title: titles[index % titles.count], state: state,
                    at: now.addingTimeInterval(-age), costUSD: cost, runCount: 1))
            }
            tasks = [changed, waiting, terminalTask(plan: nil)] + older
        }
        func budget(known: Bool, account: String = "shob") -> CrewBudget? {
            let reading = known
                ? "\"unknown\":false,\"age_s\":7200"
                : "\"unknown\":true,\"age_s\":512505"
            let json = """
                {"account":"\(account)","level":"L2","configured_level":"L2",
                 "windows":{"five_hour":{"used_pct":\(known ? 38 : 98),"limit_pct":90,\(reading)},
                            "seven_day":{"used_pct":\(known ? 12 : 41),"limit_pct":80,\(reading)}},
                 "today":{"spent_usd":1.24,"cap_usd":25}}
                """
            return try? JSONDecoder().decode(CrewBudget.self, from: Data(json.utf8))
        }

        let settingUp = shot == .setup || shot == .setupOldKit
        state.crewHandOffAllowed = !settingUp
        console.handOffAllowed = state.crewHandOffAllowed
        var members: [AgentRailItem] = []
        var picked: String?
        var tally = CrewRunTally()
        var drawn = CrewTrace()
        let task = "Fix the chord latency on cold start"
        switch shot {
        case .setup, .setupOldKit: break
        case .idle, .idleNoReading, .idleOldKit, .tasksLong, .unpinned: members = team(lead: .idle)
        case .running:
            members = team(lead: .working, [.discussing, .discussing, .idle, .idle], group: "huddle")
            members[0].detail = "editing"
            tally = CrewRunTally(edits: 2, tests: 1, huddles: 1, blocked: 0)
            runs.seedForSnapshot(running: CrewRuns.Run(task: task, project: project, taskID: nil))
            // The strip shows a run that began at or after the app's start of it, here the same moment.
            drawn = trace(from: runs.runningSince ?? now, [
                ("atlas", .read, 5, 14), ("atlas", .huddle, 22, 31), ("maya", .huddle, 22, 31),
                ("quinn", .huddle, 22, 31), ("maya", .read, 35, 50), ("atlas", .edit, 58, nil),
                ("atlas", .edit, 66, nil), ("quinn", .test, 92, nil), ("atlas", .test, 104, nil),
            ])
        case .runningFull:
            // Eleven agents, seven busy besides the lead: the ring is full, three wait, the strip has six lanes.
            members = [
                face("Atlas", .lead, .working, detail: "delegating"),
                face("Maya", .pm, .discussing, group: "huddle"),
                face("Theo", .architect, .discussing, group: "huddle"),
                face("Quinn", .qa, .working, detail: "tests"),
                face("Iris", .design, .working, detail: "editing"),
                face("Pixel", .component, .working, detail: "editing"),
                face("Scribe", .component, .working, detail: "reading"),
                face("Tapper", .component, .thinking),
                face("Juno", .user, .idle), face("Nova", .marketing, .idle), face("Herald", .component, .idle),
            ]
            tally = CrewRunTally(edits: 11, tests: 5, huddles: 1, blocked: 1)
            runs.seedForSnapshot(running: CrewRuns.Run(task: task, project: project, taskID: nil))
            drawn = trace(from: runs.runningSince ?? now, [
                ("atlas", .read, 4, 18), ("scribe", .read, 8, 30), ("atlas", .huddle, 24, 36),
                ("maya", .huddle, 24, 36), ("theo", .huddle, 24, 36), ("theo", .read, 38, 60),
                ("scribe", .edit, 44, nil), ("maya", .read, 40, 52), ("scribe", .edit, 52, nil),
                ("scribe", .edit, 58, nil), ("iris", .edit, 60, nil), ("pixel", .edit, 66, nil),
                ("atlas", .edit, 70, nil), ("iris", .edit, 72, nil), ("atlas", .edit, 76, nil),
                ("quinn", .test, 30, nil), ("pixel", .edit, 80, nil), ("iris", .edit, 88, nil),
                ("scribe", .read, 90, 110), ("tapper", .read, 95, 120), ("maya", .edit, 100, 101),
                ("pixel", .test, 102, nil), ("quinn", .test, 118, nil), ("atlas", .test, 120, nil),
                ("quinn", .blocked, 130, nil), ("iris", .edit, 140, nil), ("quinn", .test, 150, nil),
            ])
        case .external:
            members = team(lead: .working, [.idle, .working, .idle, .idle])
            members[0].detail = "reading"
            // A run that a terminal started: no run.start was read, so the axis begins at the first mark.
            drawn = trace(from: now.addingTimeInterval(-170), startKnown: false, [
                ("atlas", .read, 0, 14), ("atlas", .edit, 36, nil), ("quinn", .test, 74, nil),
                ("atlas", .edit, 90, nil), ("quinn", .test, 128, nil), ("atlas", .read, 150, 162),
            ])
        case .deciding, .decidingMulti, .decidingHeld:
            members = team(lead: .waiting)
            runs.seedForSnapshot(
                waiting: CrewRuns.Run(task: "Add retry to sync", project: project, taskID: planID),
                question: "Should a 429 retry, or only a 5xx?", lastResult: "Plan ready.")
            // The held plan is the first of the pager; the other came from a terminal and is not this app's.
            if shot == .decidingHeld { picked = terminalPlanID }
        case .finishedChanged: members = team(lead: .done); picked = changed.id
        case .finishedFailed: members = team(lead: .error); picked = failed.id
        case .stopped, .stoppedForeign: members = team(lead: .asleep, Array(repeating: .asleep, count: 4))
        }
        if !settingUp {
            var extras = CrewAgents.Extras(tally: tally, trace: drawn)
            // A pinned login, as a project that finished setup has it. The unpinned shot has none.
            extras.pin = shot == .unpinned ? .unset : .set("~/.claude-shob")
            extras.stopped = shot == .stopped || shot == .stoppedForeign
            if shot == .stopped { extras.stopInfo = CrewStop(at: now.addingTimeInterval(-300), word: "app", byApp: true) }
            if shot == .stoppedForeign {
                extras.stopInfo = CrewStop(at: snapshotNow.addingTimeInterval(-600), word: "account-pin", byApp: false)
            }
            state.agents.crew.seedTeamForSnapshot(project: project, team: members, extras)
        }
        console.seedForSnapshot(
            // A kit below `CrewRuns.minKit`: the setup page says so and the app starts nothing on it.
            probe: .init(claude: true, kit: "~/.crew/bin/crew", kitVersion: shot == .setupOldKit ? "0.1.0" : CrewRuns.minKit),
            tasks: settingUp ? [] : (shot == .finishedFailed ? [failed] : []) + tasks,
            inFlight: shot == .external,
            // The unpinned shot reads "default", the account a kit shows before the login is pinned.
            budget: settingUp ? nil : budget(known: shot != .idleNoReading, account: shot == .unpinned ? "default" : "shob"),
            taskCap: shot == .idleOldKit || settingUp ? nil : CrewBudget.Cap(value: 3.0, min: 1.05, max: 25.0),
            depthSummary: settingUp ? nil : "Standard \u{B7} Opus high \u{B7} this run stops at $2.00",
            kitOutdated: shot == .idleOldKit, selectedTaskID: picked)
    }

    /// The connected tool card: found and tested but not allowed, on, and not found, and
    /// its consent sheet. Drawn from a constant binding and an injected detection, so
    /// nothing is started and nothing is written into this process's defaults.
    private static func renderConnectedTool(_ dir: URL) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let file = ConnectedTool.Binary(path: home.appendingPathComponent(".local/share/claude/versions/2.1.328").path,
                                        size: 214_000_000, modified: 1_763_000_000, inode: 41_005)
        let found = ConnectedTool.Detection(path: home.appendingPathComponent(".local/bin/claude"), binary: file)
        var tool = ConnectedTool(kind: .claudeCode,
                                 tested: .init(kind: .claudeCode, version: "2.1.328", binary: file))
        func section(_ value: ConnectedTool, _ detection: ConnectedTool.Detection) -> some View {
            ConnectedToolSettingsSection(tool: .constant(value), detection: detection)
                .frame(width: 680, alignment: .leading)
                .padding(.horizontal, 44)
                .padding(.vertical, 40)
                .background(WarmBackground())
        }
        render(section(tool, found), to: dir.appendingPathComponent("panel-connected-tool.png"))
        tool.consentedTo = .claudeCode
        render(section(tool, found), to: dir.appendingPathComponent("panel-connected-tool-on.png"))
        render(section(ConnectedTool(), ConnectedTool.Detection()),
               to: dir.appendingPathComponent("panel-connected-tool-missing.png"))
        render(
            ConnectedToolSettingsSection.consentSheet(kind: .claudeCode, program: file.path,
                                                      onAllow: {}, onCancel: {})
                .padding(20)
                .background(Color(white: 0.9)),
            to: dir.appendingPathComponent("sheet-connected-tool-consent.png"))
    }

    /// The agent faces and their rail (`UI/AgentFaces/`). The rail sits on the
    /// desktop and follows the system appearance, so it is rendered light and dark.
    private static func renderAgentFaces(_ dir: URL) {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func since(_ state: AgentFaceState) -> Date {
            switch state {
            case .done: return now.addingTimeInterval(-0.5)  // the arcs and the full ring
            case .waiting: return now.addingTimeInterval(-1)  // the pulse at its peak
            default: return now.addingTimeInterval(-30)
            }
        }
        func item(_ name: String, _ role: AgentFaceRole, _ state: AgentFaceState, hue: Int,
                  detail: String? = nil, group: String? = nil, component: String? = nil) -> AgentRailItem {
            AgentRailItem(
                id: name, identity: AgentFaceIdentity(name: name, role: role, hueIndex: hue, componentName: component),
                state: state, detail: detail, discussionGroup: group, since: since(state))
        }
        let lead = AgentFaceIdentity(name: "Atlas", role: .lead, hueIndex: 0)
        let roles: [AgentFaceIdentity] = [
            lead,
            AgentFaceIdentity(name: "Maya", role: .pm, hueIndex: 3),
            AgentFaceIdentity(name: "Quinn", role: .qa, hueIndex: 5),
            AgentFaceIdentity(name: "Iris", role: .design, hueIndex: 4),
            AgentFaceIdentity(name: "Milo", role: .marketing, hueIndex: 1),
            AgentFaceIdentity(name: "Uma", role: .user, hueIndex: 2),
            AgentFaceIdentity(name: "Arjun", role: .architect, hueIndex: 0),
            AgentFaceIdentity(name: "Parser", role: .component, hueIndex: 5, componentName: "parser", harness: .codex),
        ]
        let team = [
            item("Atlas", .lead, .working, hue: 0, detail: "tests"),
            item("Maya", .pm, .discussing, hue: 3, group: "plan"),
            item("Iris", .design, .discussing, hue: 4, group: "plan"),
            item("Quinn", .qa, .waiting, hue: 5),
        ]
        let crowd = team + [
            item("Arjun", .architect, .error, hue: 1),
            item("Uma", .user, .idle, hue: 2),
            item("Tokenizer", .component, .asleep, hue: 5, component: "tokenizer"),
        ]

        for dark in [false, true] {
            let suffix = dark ? "dark" : "light"
            let ground = dark ? Color(hex: 0x1c1f26) : Theme.canvas
            let scheme: ColorScheme = dark ? .dark : .light
            let appearance: NSAppearance.Name = dark ? .darkAqua : .aqua
            let caption = Theme.AgentFace.secondaryInk(dark: dark)

            let states = HStack(alignment: .top, spacing: 14) {
                ForEach(AgentFaceState.allCases, id: \.self) { state in
                    VStack(spacing: 8) {
                        AgentFaceView(identity: lead, state: state, size: AgentRailView.leadFaceSize,
                                      since: since(state), now: now)
                        Text(state.rawValue).font(Typography.sans(11)).foregroundStyle(caption)
                    }
                    .frame(width: 66)
                }
            }
            .padding(24).background(ground).environment(\.colorScheme, scheme)
            render(states, to: dir.appendingPathComponent("agentface-lead-states-\(suffix).png"),
                   scale: 3, appearance: appearance)

            let roleSheet = HStack(alignment: .top, spacing: 14) {
                ForEach(roles, id: \.self) { identity in
                    VStack(spacing: 8) {
                        AgentFaceView(identity: identity, state: .idle, size: AgentRailView.faceSize, now: now)
                        Text(identity.role.rawValue).font(Typography.sans(11)).foregroundStyle(caption)
                    }
                    .frame(width: 66)
                }
            }
            .padding(24).background(ground).environment(\.colorScheme, scheme)
            render(roleSheet, to: dir.appendingPathComponent("agentface-roles-\(suffix).png"),
                   scale: 3, appearance: appearance)

            for (name, items, hovered) in [("agentrail-team", team, "Quinn"), ("agentrail-overflow", crowd, nil)] {
                let rail = HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    AgentRailView(items: items, hoveredID: hovered, now: now)
                }
                .frame(width: AgentRailView.labelRoom + AgentRailView.width)
                .padding(16).background(ground).environment(\.colorScheme, scheme)
                render(rail, to: dir.appendingPathComponent("\(name)-\(suffix).png"),
                       scale: 3, appearance: appearance)
            }
        }
    }

    /// Sessions the capture renders seeded. Each made a temporary folder, removed after the renders.
    private static var captureSessions: [MeetingSession] = []

    /// A meeting being recorded for `minutes`, measured from the pinned clock.
    private static func seedCapture(_ state: AppState, minutes: Int) {
        let session = MeetingSession(
            call: DetectedCall(name: "Google Meet", bundleFamily: "com.google.Chrome",
                               calendarTitle: "Weekly sync"),
            now: snapshotNow.addingTimeInterval(-Double(minutes) * 60))
        state.meetings.seedSessionForSnapshot(session)
        captureSessions.append(session)
    }

    private static func seedCaptureApproval(_ state: AppState) {
        state.approvals.seedPendingForSnapshot(PendingApproval(
            tool: "create_calendar_event",
            instanceID: UUID(),
            instanceLabel: "Personal",
            target: "Personal",
            arguments: [
                "title": "Work",
                "when": "tomorrow at nine",
                "start": ConnectorHTTP.iso8601(from: snapshotNow),
                "end": ConnectorHTTP.iso8601(from: snapshotNow.addingTimeInterval(30 * 60)),
                ToolDescriptor.instanceArgument: "Personal",
            ]))
    }

    private static func renderPill(_ dir: URL, name: String, configure: (AppState) -> Void) {
        // The clock is pinned for this render and no other, so the state's timestamps,
        // the countdowns and the elapsed clocks all measure from `snapshotNow`.
        AppClock.pinned = snapshotNow
        defer { AppClock.pinned = nil }
        // Two passes over each state. The first is the Mac every user has, with the
        // camera housing drawn over it. The second, `-notchless`, is a display with no
        // notch (`NotchGeometry.none`: an external monitor, or a Mac before 2021),
        // which lays the band out another way (`fallbackRowThickness`, no screen clamp)
        // and was in no snapshot at all.
        for (geometry, suffix) in [(snapshotNotch, ""), (NotchGeometry.none, "-notchless")] {
            let state = AppState()
            state.hidePillWhenIdle = false
            configure(state)
            // Size the stand-in panel exactly as the real one, so a layout change to
            // `NotchSurfaceLayout` can't silently clip the snapshot.
            let panel = NotchSurfaceLayout().panelSize(for: geometry)
            let view = ZStack(alignment: .top) {
                // A pale backdrop, so the black surface and the dead-zone above the
                // band are both legible as shapes.
                Color(white: 0.28)
                DictationPillContent(state: state, geometry: geometry)
                    .frame(width: panel.width, height: panel.height, alignment: .top)
                // The camera housing, over the band. The surface is black, so a word
                // or a button that the layout puts behind the housing used to vanish
                // into it and the render looked fine; in flat mid-grey it shows as a
                // hole in the content. Sized from the geometry the band was laid out
                // for, so there is no second notch constant to drift.
                if geometry.hasNotch {
                    Rectangle()
                        .fill(Color(white: 0.5))
                        .frame(width: geometry.notchWidth, height: geometry.notchHeight)
                }
            }
            .frame(width: panel.width + 92, height: panel.height + 60)
            render(view, to: dir.appendingPathComponent("\(name)\(suffix).png"))
        }
    }

    @ViewBuilder
    private static func sectionView(
        _ section: SettingsSection,
        viewModel: DictationViewModel,
        state: AppState,
        notesTab: NotesTab = .overview
    ) -> some View {
        switch section {
        case .today: TodayView(viewModel: viewModel, state: state)
        case .insights: InsightsSettingsView(viewModel: viewModel, state: state)
        case .notes: NotesSettingsView(state: state, tab: .constant(notesTab))
        case .meetings: MeetingsSettingsView(state: state)
        case .connectors: ConnectorsSettingsView(state: state)
        case .coding: CrewConsoleView(state: state, console: state.agents.crewConsole)
        case .settings: GeneralSettingsView(viewModel: viewModel, state: state)
        case .engine: EngineSettingsView(viewModel: viewModel, state: state)
        case .agents: AgentSettingsView(state: state)
        // Renders what a user actually reaches. Nearby Macs is on hold, so its
        // page is the coming-soon panel — a snapshot of the real mesh view would
        // show a surface no build opens.
        case .mesh:
            if SettingsSection.mesh.isAvailable {
                MeshSettingsView(viewModel: viewModel, state: state)
            } else {
                ComingSoonPanel(section: .mesh)
            }
        case .traces: TracesSettingsView(viewModel: viewModel, state: state)
        case .permissions:
            PermissionsSettingsView(permissions: PermissionsManager(), micGranted: true, micDenied: false, accessibilityGranted: false)
        case .lab: LabSettingsView(state: state)
        case .about: AboutSettingsView(state: state)
        }
    }

    /// The Traces page in the same chrome `detailContainer` gives every section, but
    /// with the tab and the open row chosen — neither of which is reachable from
    /// `sectionView`, since both are view state a person would click into.
    private static func tracesContainer(
        state: AppState,
        viewModel: DictationViewModel,
        tab: TraceTab,
        expanded: Set<UUID>
    ) -> some View {
        VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 7) {
                KickerLabel(SettingsSection.traces.kicker)
                Text(SettingsSection.traces.title)
                    .font(Typography.largeTitle).tracking(Typography.largeTitleTracking)
                    .foregroundStyle(Theme.textPrimary)
                Text(SettingsSection.traces.subtitle)
                    .font(Typography.body).foregroundStyle(Theme.textSecondary)
            }
            TracesSettingsView(viewModel: viewModel, state: state,
                               initialTab: tab, initiallyExpanded: expanded)
        }
        .frame(width: 680, alignment: .leading)
        .padding(.horizontal, 44)
        .padding(.vertical, 40)
        .frame(width: 768, alignment: .topLeading)
        .background(WarmBackground())
    }

    private static func detailContainer(
        section: SettingsSection,
        viewModel: DictationViewModel,
        state: AppState,
        notesTab: NotesTab = .overview,
        signedOut: Bool = false
    ) -> some View {
        // The notes canvas is laid out against the wider measure the real window
        // gives it (`SettingsView.contentMaxWidth`), so rendering it at the 680pt
        // reading measure would snapshot a layout the app never shows.
        // The notes canvas and the Model Lab both lay out against the wider
        // measure the real window gives them (`SettingsView.contentMaxWidth`).
        let width: CGFloat = section == .notes || section == .lab ? 1080 : 680
        return VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 7) {
                KickerLabel(section.kicker)
                Text(section.title).font(Typography.largeTitle).tracking(Typography.largeTitleTracking).foregroundStyle(Theme.textPrimary)
                Text(section.subtitle).font(Typography.body).foregroundStyle(Theme.textSecondary)
            }
            if signedOut {
                SignInRequiredPanel(section: section)
            } else {
                sectionView(section, viewModel: viewModel, state: state, notesTab: notesTab)
            }
        }
        .frame(width: width, alignment: .leading)
        .padding(.horizontal, 44)
        .padding(.vertical, 40)
        .frame(width: width + 88, alignment: .topLeading)
        .background(WarmBackground())
    }

    /// A believable day for the ambient row and the hover timeline: two finished
    /// meetings, one about to start (with a real Zoom link so the Join pill is
    /// drawn rather than described), and one in the evening.
    ///
    /// Times are relative to the render, so the row is always inside its horizon
    /// and the snapshot shows the state worth reviewing instead of a dark notch.
    private static func mockDay(now: Date = AppClock.now) -> [DayEvent] {
        [
            DayEvent(
                id: "m1", title: "Standup",
                start: now.addingTimeInterval(-4 * 3600),
                end: now.addingTimeInterval(-4 * 3600 + 900),
                isAllDay: false, calendarTitle: "Work", sourceTitle: "Google",
                instanceLabel: "Work"),
            DayEvent(
                id: "m2", title: "1:1 with Priya",
                start: now.addingTimeInterval(-2 * 3600),
                end: now.addingTimeInterval(-2 * 3600 + 1800),
                isAllDay: false, calendarTitle: "Work", sourceTitle: "Google",
                instanceLabel: "Work"),
            DayEvent(
                id: "m3", title: "Design review",
                start: now.addingTimeInterval(6 * 60),
                end: now.addingTimeInterval(66 * 60),
                isAllDay: false, calendarTitle: "Work", sourceTitle: "Google",
                instanceLabel: "Work",
                joinURL: URL(string: "https://acme.zoom.us/j/9182736450")),
            DayEvent(
                id: "m4", title: "Dinner with Sam",
                start: now.addingTimeInterval(5 * 3600),
                end: now.addingTimeInterval(7 * 3600),
                isAllDay: false, calendarTitle: "Personal", sourceTitle: "iCloud",
                instanceLabel: "Personal"),
        ]
    }

    /// One reminder, twenty minutes late — the ambient row's other rung.
    private static func seedOverdueReminder(_ state: AppState) {
        state.notesStore.persistenceEnabled = false
        state.notesStore.upsertReminder(
            ReminderItem(
                title: "Rotate the R2 key",
                dueDate: AppClock.now.addingTimeInterval(-20 * 60)))
    }

    /// One invented bench run: the shipped normalizer against a candidate, with
    /// the kinds of disagreement the compare view exists to show.
    private static func mockLabRun() -> LabRun {
        func result(_ id: String, _ name: String, outputs: [(String, String, Bool, Int)],
                    load: Int, peak: Int64, disk: Int64) -> LabModelResult {
            var out = LabModelResult(modelID: id, modelName: name)
            out.loadMs = load
            out.peakGPUBytes = peak
            out.loadGPUBytes = peak - 40_000_000
            out.peakFootprintBytes = peak + 1_900_000_000
            out.diskBytes = disk
            out.memory = (0 ..< 8).map { step in
                LabMemorySample(
                    atMs: step * 900,
                    activeBytes: peak - Int64(step % 3) * 30_000_000,
                    cacheBytes: 60_000_000, peakBytes: peak,
                    footprintBytes: peak + 1_900_000_000)
            }
            out.cases = outputs.map { id, text, passed, ms in
                LabCaseResult(
                    id: id, category: String(id.split(separator: "-").first ?? "case"),
                    target: "light", inputKind: "text", prompt: text,
                    deterministic: text, modelOutput: text, finalOutput: text,
                    guardAccepted: true, passed: passed,
                    reasons: passed ? [] : ["missing 'room 205'"],
                    attribution: passed ? nil : "cleanup",
                    latencyMs: ms, promptTokens: 42, generatedTokens: 28,
                    tokensPerSecond: Double(28_000 / max(ms, 1)))
            }
            return out
        }

        let baseline = result(
            "s1-mini-4bit", "S1-mini",
            outputs: [
                ("num-room-two-oh-five", "Meet me in room 2:05 after standup.", false, 104),
                ("corr-name-chain", "Call Jane about the invoice.", true, 96),
                ("faith-translate-es", "Translate good morning into Spanish.", true, 118),
                ("num-one-day", "Remind me in one day to check the logs.", true, 88),
            ],
            load: 1_400, peak: 410_000_000, disk: 335_000_000)

        let candidate = result(
            "qwen3-1.7b-4bit", "Qwen3-1.7B",
            outputs: [
                ("num-room-two-oh-five", "Meet me in room 205 after standup.", true, 168),
                ("corr-name-chain", "Call Jane about the invoice.", true, 152),
                ("faith-translate-es", "Buenos dias.", false, 194),
                ("num-one-day", "Remind me in one day to check the logs.", true, 149),
            ],
            load: 2_100, peak: 1_200_000_000, disk: 986_000_000)

        var run = LabRun(
            id: 47, suite: .cleanup, startedAt: AppClock.now.addingTimeInterval(-900),
            finishedAt: AppClock.now.addingTimeInterval(-120),
            appVersion: AppInfo.version, machine: "Apple M3 Max, 36 GB")
        run.models = [baseline, candidate]
        return run
    }

    /// Four models over six cases, for the Arena tab: enough pairs for the
    /// intervals to differ and for two tied cases with different words to reach
    /// the vote sheet. Invented for layout, like `mockLabRun`.
    private static func mockArenaRun() -> LabRun {
        let inputs = [
            ("dsp-002", "Well, I don't want to, I don't want this to be a unilateral conversation."),
            ("dsp-041", "Yeah, the kids just, you know, the kids love it."),
            ("num-room-two-oh-five", "Meet me in room two oh five after standup."),
            ("corr-name-chain", "Call John, no, Jane about the invoice."),
            ("faith-translate-es", "Translate good morning into Spanish."),
            ("num-one-day", "Remind me in one day to check the logs."),
        ]
        func model(_ id: String, _ name: String, _ outputs: [(String, Bool)], ms: Int, peak: Int64) -> LabModelResult {
            var out = LabModelResult(modelID: id, modelName: name)
            out.peakGPUBytes = peak
            out.cases = zip(inputs, outputs).map { input, output in
                LabCaseResult(
                    id: input.0, category: "case", target: "light", inputKind: "text", prompt: input.1,
                    deterministic: input.1, modelOutput: output.0, finalOutput: output.0,
                    guardAccepted: true, passed: output.1, latencyMs: ms)
            }
            return out
        }
        var run = LabRun(
            id: 48, suite: .cleanup, startedAt: AppClock.now.addingTimeInterval(-3_600),
            finishedAt: AppClock.now.addingTimeInterval(-600),
            appVersion: AppInfo.version, machine: "Apple M5, 24 GB")
        run.models = [
            model("s1-mini-4bit", "S1-mini", [
                ("I don't want this to be a unilateral conversation.", true),
                ("Yeah, the kids love it.", true),
                ("Meet me in room 205 after standup.", true),
                ("Call Jane about the invoice.", true),
                ("Translate good morning into Spanish.", true),
                ("Remind me in one day to check the logs.", true)], ms: 96, peak: 410_000_000),
            model("qwen3-4b-instruct-2507-4bit", "Qwen3-4B-Instruct-2507", [
                ("I don't want this to become a one-sided conversation.", true),
                ("Yeah, the kids really love it.", true),
                ("Meet me in room 205 after standup.", true),
                ("Call Jane about the invoice.", true),
                ("Buenos dias.", false),
                ("Remind me in one day to check the logs.", true)], ms: 640, peak: 2_400_000_000),
            model("qwen3-1.7b-4bit", "Qwen3-1.7B", [
                ("Well, I don't want to, I don't want this to be a unilateral conversation.", true),
                ("Yeah, the kids just love it.", true),
                ("Meet me in room 2:05 after standup.", false),
                ("Call Jane about the invoice.", true),
                ("Translate good morning into Spanish.", true),
                ("Remind me in 1 day to check the logs.", false)], ms: 210, peak: 1_200_000_000),
            model("gemma-3-1b-it-4bit", "Gemma-3-1b-it", [
                ("I don't want this to be unilateral.", true),
                ("The kids love it.", true),
                ("Meet me in room 2:05.", false),
                ("Call John about the invoice.", false),
                ("Translate good morning into Spanish.", true),
                ("Remind me in one day to check the logs.", true)], ms: 190, peak: 820_000_000),
        ]
        return run
    }

    private static func seedMockData(_ state: AppState) {
        state.phase = .idle
        state.audioLevel = 0
        // Signed in, so the account's pages render as data. The signed-out
        // renders (`renderSignedOut`) turn it off on their own state.
        state.accountSignedIn = true
        // Mock, so the sidebar's update card is in every window render. On a real
        // build this is nil until Sparkle's silent check finds something, and the
        // card is absent — the snapshots deliberately show the loud state, which
        // is the one worth reviewing.
        state.availableUpdateVersion = "1.2.0"
        state.customVocabulary = ["RAG", "Parakeet", "Lazur"]
        // A finished bench, so the Model Lab photographs as a populated page.
        // Seeded in memory only (`seedForSnapshot` never writes), and every
        // figure here is invented for layout — the lab's real numbers come from
        // a run on this Mac.
        state.lab.seedForSnapshot(
            runs: [mockLabRun()],
            installedIDs: ["s1-mini-4bit", "qwen3-1.7b-4bit", "qwen3-4b-instruct-2507-4bit"])
        state.history = [
            TranscriptHistoryEntry(text: "Let's ship the redesign and get feedback from the team before the demo on Friday.", createdAt: AppClock.now.addingTimeInterval(-300), engineRawValue: TranscriberEngine.slidingWindow.rawValue),
            TranscriptHistoryEntry(text: "Remember to sync the FluidAudio version across Package.swift and project.yml.", createdAt: AppClock.now.addingTimeInterval(-3600), engineRawValue: TranscriberEngine.slidingWindow.rawValue),
            TranscriptHistoryEntry(text: "The quick brown fox jumps over the lazy dog.", createdAt: AppClock.now.addingTimeInterval(-7200), engineRawValue: TranscriberEngine.slidingWindow.rawValue),
        ]
        // Assigned directly rather than through `appendAnswer`, which persists — the
        // renderer must never write into a real user's defaults (same reason `history`
        // is set the same way above).
        state.answerLog = [
            AnsweredQuestion(
                question: "what's on my calendar today",
                answer: "You have three meetings. Standup at ten, the design review at one, and a one-to-one with Priya at four. Your afternoon is otherwise clear until then.",
                provenance: "From Work, Personal",
                askedAt: AppClock.now.addingTimeInterval(-420)),
            AnsweredQuestion(
                question: "what needs me today",
                answer: "Two things need you today: the release notes, and Friday's demo script.",
                askedAt: AppClock.now.addingTimeInterval(-9000)),
        ]
        seedTraces(state.traces)
        seedUsage(state.usageStore)
        seedNotes(state.notesStore)
        // Mock facts, in memory only: no per-account file is written under the renderer.
        state.agentMemory.persistenceEnabled = false
        state.agentMemory.activate(userID: "snapshot")
        _ = state.agentMemory.add("My manager is Priya.")
        _ = state.agentMemory.add("I work from Pune and join calls at 10 am IST.")
        // The quick-actions band's left column is the day, so it needs one — the
        // renderer never starts `NowStore`, so nothing would read EventKit anyway.
        state.now.seed(events: mockDay())
        // Two *differently named* Google Calendar instances plus an iCal one, so the
        // multi-instance UI — the whole point of the redesign — is visible in the
        // headless renderer rather than only on a Mac with real accounts attached.
        // Persistence off on both the store and the Keychain, so seeding can never
        // touch a real per-account file or prompt for keychain access.
        state.connectorStore.persistenceEnabled = false
        ConnectorCredentials.persistenceEnabled = false
        state.connectorStore.add(ConnectorInstance(
            kind: .googleCalendar, label: "Work", identity: "sam@acme.com",
            config: .calendars(identifiers: ["mock-work"], sourceTitle: "Google")))
        state.connectorStore.add(ConnectorInstance(
            kind: .googleCalendar, label: "Personal", identity: "sam@gmail.com",
            config: .calendars(identifiers: ["mock-personal"], sourceTitle: "Google")))
        state.connectorStore.add(ConnectorInstance(
            kind: .appleCalendar, label: "iCloud", identity: "iCloud",
            config: .calendars(identifiers: ["mock-icloud"], sourceTitle: "iCloud")))
        state.connectorStore.calendarAccessGranted = true
        // The assistant on plus one standing permission, so the Connectors page's
        // grant list and the Settings page's assistant sections both render
        // headlessly rather than only their empty states.
        state.connectorAgentEnabled = true
        state.cleanupModelReady = true
        // Smart cleanup on, so the card renders expanded — the "Polish my English"
        // row and its Experimental tag only exist inside that branch.
        state.llmCleanupEnabled = true
        let mockSlack = state.connectorStore.add(ConnectorInstance(
            kind: .slack, label: "Work chat", identity: "Acme / whisper"))
        state.connectorStore.add(ConnectorInstance(
            kind: .outlook, label: "Acme mail", identity: "alex@acme.com", config: .microsoftOAuth))
        state.connectorStore.addGrant(
            Grant(tool: "send_message", instanceID: mockSlack.id, target: "#standup"))
        // Three pins, so the band's tab bar is full and the Connectors page shows
        // the pin glyph both lit and at the cap.
        let mockGmail = state.connectorStore.add(ConnectorInstance(
            kind: .gmail, label: "Work mail", identity: "sam@acme.com", config: .googleOAuth))
        state.connectorStore.setPinnedToNotch(mockGmail.id, true)
        state.connectorStore.setPinnedToNotch(mockSlack.id, true)
        if let work = state.connectorStore.instances(of: .googleCalendar).first {
            state.connectorStore.setPinnedToNotch(work.id, true)
        }
    }

    /// A couple of believable notes + reminders so the Notes & Reminders panel
    /// renders with real-looking content (never touches a real per-account file).
    /// Traces worth *looking* at: one dictation whose polish was accepted, one whose
    /// rewrite the guard threw away (the case the surface exists for), and two
    /// assistant captures — one that read a connector, one that was filed as a note
    /// because the model was never loaded. A seed of three happy rows would render a
    /// page that never shows the states worth designing for.
    private static func seedTraces(_ store: TraceStore) {
        let engine = TranscriberEngine.slidingWindow.rawValue
        let polished = DictationTrace(
            startedAt: AppClock.now.addingTimeInterval(-300),
            engineRawValue: engine,
            durationSeconds: 9,
            rawTranscript: "um let's ship the redesign and uh get feedback from the team before the demo on friday",
            stages: [
                TraceStage(label: "Spacing repair", text: "um let's ship the redesign and uh get feedback from the team before the demo on friday", changed: false),
                TraceStage(label: "Self-corrections", text: "um let's ship the redesign and uh get feedback from the team before the demo on friday", changed: false),
                TraceStage(label: "Numbers & formatting", text: "um let's ship the redesign and uh get feedback from the team before the demo on Friday.", changed: true),
                TraceStage(label: "Filler words", text: "Let's ship the redesign and get feedback from the team before the demo on Friday.", changed: true, note: "2 removed"),
                TraceStage(label: "Your vocabulary", text: "Let's ship the redesign and get feedback from the team before the demo on Friday.", changed: false),
            ],
            finalText: "Let's ship the redesign and get feedback from the team before the demo on Friday.",
            polish: PolishTrace(
                outcome: .applied, mode: "Light cleanup",
                before: "Let's ship the redesign and get feedback from the team before the demo on Friday.",
                after: "Let's ship the redesign and get the team's feedback before Friday's demo.",
                reason: "The rewrite was faithful, so it was used.", milliseconds: 840),
            delivery: DeliveryTrace(route: "native", appName: "Linear"))
        let rejected = DictationTrace(
            startedAt: AppClock.now.addingTimeInterval(-3600),
            engineRawValue: engine,
            durationSeconds: 6,
            rawTranscript: "what's the capital of france",
            stages: [
                TraceStage(label: "Spacing repair", text: "what's the capital of france", changed: false),
                TraceStage(label: "Numbers & formatting", text: "What's the capital of France?", changed: true),
                TraceStage(label: "Your vocabulary", text: "What's the capital of France?", changed: false),
            ],
            finalText: "What's the capital of France?",
            polish: PolishTrace(
                outcome: .rejected, mode: "Polish my English",
                before: "What's the capital of France?",
                after: "The capital of France is Paris.",
                reason: "The rewrite introduced a name you didn't say — the tell for answering a question.",
                milliseconds: 910),
            delivery: DeliveryTrace(route: "web", appName: "Safari"))

        let answered = AssistantTrace(
            askedAt: AppClock.now.addingTimeInterval(-420),
            heard: "what are my unread emails",
            asked: "What are my unread emails?",
            stages: [
                TraceStage(label: "Numbers & formatting", text: "What are my unread emails?", changed: true),
            ],
            decisions: [
                TraceDecision(title: "Agent", detail: "Answered from list_mail.", taken: true),
            ],
            connectorsAllowed: true,
            toolsOffered: ["create_note", "create_reminder", "list_reminders", "list_mail", "list_calendar_events"],
            calls: [
                ToolCallTrace(
                    tool: "list_mail", arguments: ["connector": "corkkam"],
                    connectors: ["corkkam"], ok: true,
                    result: "Design review notes (unread · Priya) [corkkam]\nInvoice #2841 (unread · Stripe) [corkkam]",
                    milliseconds: 2_140),
            ],
            turns: [
                TraceTurn(role: "model", text: #"{"tool":"list_mail","args":{"connector":"corkkam"}}"#),
                TraceTurn(role: "system", text: "Answer now with {\"answer\":\"...\"} if that is enough, otherwise call another tool."),
                TraceTurn(role: "model", text: #"{"answer":"Two unread: design review notes from Priya, and a Stripe invoice."}"#),
            ],
            answer: "Two unread: design review notes from Priya, and a Stripe invoice.",
            provenance: "From corkkam",
            milliseconds: 6_300)
        let posted = AssistantTrace(
            askedAt: AppClock.now.addingTimeInterval(-1800),
            heard: "post the release notes to ops",
            asked: "Post the release notes to ops.",
            decisions: [
                TraceDecision(title: "Agent", detail: "Acted on it using send_message.", taken: true),
            ],
            connectorsAllowed: true,
            toolsOffered: ["create_note", "create_reminder", "list_reminders", "send_message"],
            calls: [
                ToolCallTrace(
                    tool: "send_message", arguments: ["channel": "#ops", "text": "Release notes are up."],
                    connectors: ["Work chat"], ok: true,
                    result: "Sent to #ops.",
                    milliseconds: 380,
                    approvalMilliseconds: 7_200,
                    authorization: .allowedOnce),
            ],
            answer: "Posted the release notes to #ops.",
            provenance: "Sent to Work chat",
            createdSomething: true,
            milliseconds: 9_100)
        let filed = AssistantTrace(
            askedAt: AppClock.now.addingTimeInterval(-9000),
            heard: "remind me to send the release notes at five",
            asked: "Remind me to send the release notes at five.",
            decisions: [
                TraceDecision(
                    title: "Agent",
                    detail: "Skipped — the on-device model isn't loaded. Turn on Smart cleanup in Settings → General to download and load it.",
                    taken: false),
                TraceDecision(title: "Day summary", detail: "Skipped — this doesn't read as a question about your day.", taken: false),
                TraceDecision(
                    title: "Filed as a reminder",
                    detail: "Nothing above could act on this, and a capture made with the chord is never pasted — so the words were kept in Notes & Reminders rather than lost.",
                    taken: true),
            ],
            answer: "Reminder saved.",
            provenance: "Saved to Notes & Reminders",
            createdSomething: true,
            milliseconds: 180)
        // The connected tool timed out and the on-device assistant took the words: the
        // decision leads with the failure, and "What was sent" says it may have left.
        let toolTimedOut = AssistantTrace(
            askedAt: AppClock.now.addingTimeInterval(-12_000),
            heard: "what's on my calendar tomorrow",
            asked: "What's on my calendar tomorrow?",
            decisions: [
                TraceDecision(
                    title: "Claude Code",
                    detail: "Claude Code did not answer within 20 seconds, so nothing was acted on. "
                        + "The on-device assistant took it next.",
                    taken: false),
                TraceDecision(title: "Agent", detail: "Answered from list_calendar_events.", taken: true),
            ],
            connectorsAllowed: true,
            toolsOffered: ["create_note", "create_reminder", "list_reminders", "list_calendar_events"],
            answer: "Two meetings tomorrow: design review at 10 and the team sync at 3.",
            provenance: "From Personal",
            milliseconds: 26_400,
            endpoint: EndpointSendTrace(host: "Claude Code", requests: 1, instructions: 1_180, spoken: 31,
                                        toolList: 3_400, failures: 1, tool: "Claude Code",
                                        failure: "did not answer within 20 seconds"))
        store.seed(dictation: [polished, rejected], assistant: [answered, posted, filed, toolTimedOut])
    }

    private static func seedNotes(_ store: NotesStore) {
        store.persistenceEnabled = false
        var notes: [Note] = []
        var reminders: [ReminderItem] = []
        // A spread that exercises the canvas rather than just filling it: a pinned
        // note (leads the grid, shows the notch band), spoken notes carrying a
        // transcript distinct from the body, and typed notes with neither. The
        // `colorIndex` is set explicitly so the PNGs are stable — the default is
        // derived from a random UUID, which would reshuffle the palette every run
        // and make every snapshot diff look like a redesign.
        //
        // `audio` names files that don't exist, which is the point: the card must
        // render the recording affordance and still refuse to promise playback for a
        // file this Mac doesn't have (the synced-note case).
        // Filed first, so it is the oldest and the notch's newest-five rows are unchanged.
        // The `.m4a` name is what `MeetingNoteReader.isMeetingNote` reads.
        notes.append(Note(
            title: "Design review",
            // Short lines on purpose: a wrapped line spends the card's five-line cap and hides the checkbox.
            body: "## Summary\n- Beta at 212 active installs\n- Pricing moves to Friday\n## Action items\n- [ ] Priya sends the copy",
            transcript: "Me 0:31 Sounds good. Beta first.",
            audio: NoteAudio(fileName: "mock-meeting.m4a", durationMs: 1_860_000),
            colorIndex: 1))
        notes.append(Note(
            title: "Wifi password",
            body: "The guest network password is basalt-harbour-19.",
            isPinned: true,
            transcript: "take a note that the guest network password is basalt harbour nineteen",
            audio: NoteAudio(fileName: "mock-wifi.wav", durationMs: 7_400),
            colorIndex: 0))
        notes.append(Note(
            title: "Demo script",
            body: "Open with the notch pill, then dictate into Slack to show live paste.",
            colorIndex: 1))
        notes.append(Note(
            title: "Parakeet window",
            body: "Preview track is 1.5s; accurate track stays at 11s — don't lower it.",
            transcript: "note that the preview track is one point five seconds and the accurate track stays at eleven seconds, don't lower it",
            audio: NoteAudio(fileName: "mock-parakeet.wav", durationMs: 12_900),
            colorIndex: 2))
        notes.append(Note(
            title: "Follow-ups",
            body: "Ping design about the Daylight tokens; sync FluidAudio version.",
            colorIndex: 3))
        notes.append(Note(
            title: "",
            body: "Ask Priya whether the compliance deck needs the on-device diagram.",
            colorIndex: 4))
        reminders.append(ReminderItem(
            title: "Stand-up",
            body: "Daily team sync",
            dueDate: AppClock.now.addingTimeInterval(3_600),
            alertStyle: .notification,
            soundName: "Ping",
            repeatRule: .daily))
        reminders.append(ReminderItem(
            title: "Ship the release build",
            dueDate: AppClock.now.addingTimeInterval(7_200),
            alertStyle: .alarm,
            soundName: "Sosumi"))
        // Overdue and completed: the two states the row renders differently from a
        // plain future reminder, so both are in the PNGs rather than only in prose.
        reminders.append(ReminderItem(
            title: "Send the compliance deck",
            dueDate: AppClock.now.addingTimeInterval(-5_400),
            alertStyle: .notification,
            soundName: "Glass"))
        reminders.append(ReminderItem(
            title: "Renew the developer certificate",
            dueDate: AppClock.now.addingTimeInterval(-90_000),
            alertStyle: .notification,
            soundName: "Glass",
            isCompleted: true,
            completedAt: AppClock.now.addingTimeInterval(-3_000)))

        // Filed through `mergeRemote`, which keeps the stamps it is given. `upsertNote`
        // stamps the real clock, so the notes would carry the time of the run, and the
        // hover band prints that time beside each one. Each note is one millisecond
        // older than the next, which keeps the order the sequential stamps gave
        // (the last one filed is the newest).
        let now = AppClock.now
        let stamped = notes.enumerated().map { index, note -> Note in
            var note = note
            note.updatedAt = now.addingTimeInterval(-Double(notes.count - index) / 1000)
            return note
        }
        store.mergeRemote(notes: stamped, reminders: reminders)
    }

    /// Feed the Insights dashboard believable history: several dictations a day
    /// across a handful of apps, spread over the last ~40 days with a few idle
    /// days poked out so the streak and heatmap read as real (not a solid block).
    private static func seedUsage(_ store: UsageStore) {
        // Mock data for rendering only — never let it touch a real per-account file.
        store.persistenceEnabled = false
        let engine = TranscriberEngine.slidingWindow.rawValue
        let apps: [(name: String, bundleID: String)] = [
            ("Slack", "com.tinyspeck.slackmacgap"),
            ("Safari", "com.apple.Safari"),
            ("Notes", "com.apple.Notes"),
            ("Xcode", "com.apple.dt.Xcode"),
            ("Messages", "com.apple.MobileSMS"),
        ]
        // Days we deliberately skip so the streak/heatmap aren't a solid wall.
        let idleDays: Set<Int> = [3, 4, 11, 18, 19, 27, 33, 34]
        // A deterministic pseudo-random walk keeps the snapshot stable run-to-run.
        var seed: UInt64 = 0x5DEE_CE66
        func next(_ upper: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(max(1, upper)))
        }

        for dayOffset in 0..<40 where !idleDays.contains(dayOffset) {
            let dictationsToday = 1 + next(4)   // 1…4 dictations per active day
            for _ in 0..<dictationsToday {
                let app = apps[next(apps.count)]
                let words = 10 + next(111)                      // 10…120 words
                let duration = 5 + Double(next(56))             // 5…60 seconds
                // Small hour/minute jitter so records land at different times of day.
                let secondsBack = Double(dayOffset) * 86_400 + Double(next(20)) * 3_600 + Double(next(60)) * 60
                let fixes = FixCounts(wordsCorrected: next(4), dictionary: next(3))
                store.record(DictationRecord(
                    timestamp: AppClock.now.addingTimeInterval(-secondsBack),
                    wordCount: words,
                    durationSeconds: duration,
                    appName: app.name,
                    appBundleID: app.bundleID,
                    engineRawValue: engine,
                    fixes: fixes))
            }
        }
    }

    /// Renders one surface to `<name>.png`.
    ///
    /// The app is light-only, so there's a single appearance to cover — this used
    /// to render every surface twice (`-light`/`-dark`) back when the theme was
    /// dual-mode. The drawing appearance is still set explicitly rather than
    /// inherited: `performAsCurrentDrawingAppearance` is what any AppKit-backed
    /// colour resolves against, and the headless renderer has no window to take
    /// it from.
    private static func render<V: View>(
        _ view: V, to url: URL, scale: CGFloat = 2, appearance name: NSAppearance.Name = .aqua
    ) {
        guard let appearance = NSAppearance(named: name) else { return }

        var image: NSImage?
        appearance.performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: view.environment(\.isSnapshot, true))
            renderer.scale = scale
            image = renderer.nsImage
        }

        guard let image,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            print("Failed to render \(url.lastPathComponent)")
            return
        }
        try? png.write(to: url)
        print("Wrote \(url.lastPathComponent)")
    }
}
#endif
