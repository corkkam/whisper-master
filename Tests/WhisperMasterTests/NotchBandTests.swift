import XCTest
@testable import WhisperMaster

/// `NotchBand` against a copy of the old lists.
///
/// The notch used to decide what it showed in six places that were kept in step by hand: the
/// `show*` chain in `DictationPillContent`, `isNotchRow`, `surfaceKind`, `isExpanded`, the hit-test
/// list, the window's `setInteractive` list in `AppDelegate`, and `AppState.notchIsOccupied`. The
/// `Legacy` struct below is a verbatim copy of that code. For every single rung and every pair of
/// rungs, the table has to give the same winner, form, width, clicks (the view's and the window's),
/// hover answer and expansion. Where the old lists disagreed, the table keeps the old answer and the
/// disagreement is a named `NotchBand.Exception`, pinned by its own test.
///
/// The next change deletes `Legacy`.
@MainActor
final class NotchBandTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var capture: MeetingSession!

    override func setUp() {
        super.setUp()
        AppClock.pinned = now
        capture = MeetingSession(
            call: DetectedCall(name: "Google Meet", bundleFamily: "com.google.Chrome",
                               calendarTitle: "Weekly sync"),
            now: now.addingTimeInterval(-600))
    }

    override func tearDown() {
        capture.discardForTermination()
        AppClock.pinned = nil
        super.tearDown()
    }

    // MARK: - The rungs

    private struct Rung {
        let name: String
        let band: NotchBand
        let apply: (AppState) -> Void
    }

    private func dayEvent(join: Bool) -> DayEvent {
        DayEvent(
            id: "m", title: "Design review", start: now.addingTimeInterval(6 * 60),
            end: now.addingTimeInterval(66 * 60), isAllDay: false, calendarTitle: "Work",
            sourceTitle: "Google", instanceLabel: "Work",
            joinURL: join ? URL(string: "https://acme.zoom.us/j/9182736450") : nil)
    }

    /// One state for each rung, and the variants that change a list's answer: a Shed and a Crew ask
    /// (both are the agent ask band), a confirmation with no tap target, a long answer, a day item
    /// with and without a control, and the preparing-models phase.
    private var rungs: [Rung] {
        let session = AgentSession(id: "s1", repo: "repo", state: .running, activity: "Editing")
        let longAnswer = String(repeating: "Three meetings today, and the first is at ten. ", count: 6)
        return [
            Rung(name: "approval", band: .approval) {
                $0.approvals.seedPendingForSnapshot(PendingApproval(
                    tool: "create_calendar_event", instanceID: UUID(), instanceLabel: "Personal",
                    target: "Personal", arguments: ["title": "Work"]))
            },
            Rung(name: "agent ask", band: .agentAsk) {
                $0.agents.seedForSnapshot(
                    ask: .approval(AgentApproval(
                        requestID: "r1", tool: "Bash", headline: "Run ls", detail: "repo")),
                    sessions: [AgentSession(id: "s1", repo: "repo", state: .awaitingPermission)])
            },
            Rung(name: "agent ask from Shed", band: .agentAsk) {
                $0.agents.shed.seedForSnapshot(
                    sessions: [AgentSession(id: "sh1", repo: "repo", state: .awaitingPermission)],
                    ask: .approval(AgentApproval(
                        requestID: "r2", tool: "Bash", headline: "Run ls", detail: "repo")))
            },
            Rung(name: "agent ask from Crew", band: .agentAsk) {
                $0.agents.crewRuns.seedForSnapshot(
                    waiting: CrewRuns.Run(task: "Cut it", project: "/p", taskID: "t-1"),
                    question: "Ship it?", lastResult: "")
                $0.agents.crewRuns.showLast()
            },
            Rung(name: "draft", band: .draft) {
                $0.agentDraft = AgentDraft(
                    kind: .insertText, text: "Hi",
                    app: SelectionReader.FrontApp(bundleID: "com.apple.Notes", name: "Notes", pid: 1),
                    selection: nil, copyOnlyReason: nil)
                $0.agentDraftAt = AppClock.now
            },
            Rung(name: "agent glance", band: .agentGlance) {
                $0.agents.seedGlanceForSnapshot(sessions: [
                    AgentSession(id: "s1", repo: "repo", state: .idle)
                ])
            },
            Rung(name: "agent working", band: .agentWorking) {
                $0.agents.seedGlanceForSnapshot(sessions: [session], openSessionID: "s1")
                $0.agents.reveal(sessionID: "s1")
            },
            Rung(name: "agent reply", band: .agentReply) {
                $0.agents.seedReplyForSnapshot(
                    session: AgentSession(id: "s1", repo: "repo", state: .idle),
                    reply: "Done.", duration: 5)
            },
            Rung(name: "due reminder", band: .dueReminder) {
                $0.dueReminder = ReminderItem(
                    title: "Call", dueDate: AppClock.now, alertStyle: .notification)
                $0.dueReminderAt = AppClock.now
            },
            Rung(name: "confirmation", band: .commandConfirmation) {
                $0.commandConfirmation = "Saved"
                $0.commandConfirmationAt = AppClock.now
            },
            Rung(name: "confirmation without a tap target", band: .commandConfirmation) {
                $0.commandConfirmation = "Heard nothing"
                $0.commandConfirmationTarget = .none
                $0.commandConfirmationAt = AppClock.now
            },
            Rung(name: "day summary", band: .daySummary) {
                $0.activeDaySummary = DaySummary(
                    headline: "Three meetings.", detail: "Work", events: [], gaps: [], scopedTo: nil)
                $0.daySummaryAt = AppClock.now
            },
            Rung(name: "long answer", band: .daySummary) {
                $0.activeDaySummary = DaySummary(
                    headline: longAnswer, detail: "Work", events: [], gaps: [], scopedTo: nil,
                    question: "What is my day?")
                $0.daySummaryAt = AppClock.now
            },
            Rung(name: "undelivered", band: .undelivered) {
                $0.undeliveredText = "Ship it"
                $0.undeliveredTranscriptAt = AppClock.now
            },
            Rung(name: "agent nudge", band: .agentNudge) {
                $0.agents.seedNudgeForSnapshot(
                    AgentAttention.Event(sessionID: "s2", repo: "kunai", kind: .needsYou),
                    sessions: [AgentSession(id: "s2", repo: "kunai", state: .awaitingPermission)])
            },
            Rung(name: "learned word", band: .learned) {
                $0.learnedTerm = "Kubernetes"
                $0.learnedTermAt = AppClock.now
            },
            Rung(name: "cleanup ready", band: .cleanupReady) { $0.cleanupModelReadyAt = AppClock.now },
            Rung(name: "meeting offer", band: .meeting) {
                $0.meetings.seedPromptForSnapshot(DetectedCall(
                    name: "Slack huddle", bundleFamily: "com.tinyspeck.slackmacgap",
                    calendarTitle: "Design review"))
            },
            Rung(name: "bluetooth", band: .bluetooth) { $0.bluetoothInputActive = true },
            Rung(name: "gentle reminder", band: .reminder) { $0.activeReminder = "Stretch your legs" },
            Rung(name: "download", band: .download) {
                $0.download = ModelDownloadSnapshot(fractionCompleted: 0.5, detail: "")
            },
            Rung(name: "failed", band: .failed) { $0.phase = .failed("No network") },
            Rung(name: "polished", band: .polished) {
                $0.polishedText = "Let's ship the notch today."
                $0.polishedAt = AppClock.now
            },
            Rung(name: "listening", band: .listening) { $0.phase = .recording },
            Rung(name: "polishing", band: .polishing) { $0.isPolishing = true },
            Rung(name: "preparing the engine", band: .preparing) { $0.preparingEngine = .slidingWindow },
            Rung(name: "stopping", band: .transcribing) { $0.phase = .stopping },
            Rung(name: "preparing models", band: .transcribing) { $0.phase = .preparingModels },
            Rung(name: "delivered", band: .delivered) { $0.deliveredAt = AppClock.now },
            Rung(name: "ready notice", band: .readyNotice) { $0.readyNoticeAt = AppClock.now },
            Rung(name: "Shed working", band: .shedWorking) {
                $0.agents.shed.seedForSnapshot(sessions: [
                    AgentSession(id: "sh1", repo: "repo", state: .running)
                ])
            },
            Rung(name: "day item with a control", band: .ambient) {
                $0.now.seed(events: [self.dayEvent(join: true)], now: self.now)
            },
            Rung(name: "day item without a control", band: .ambient) {
                $0.now.seed(events: [self.dayEvent(join: false)], now: self.now)
            },
            Rung(name: "capture at rest", band: .captureOnly) {
                $0.meetings.seedSessionForSnapshot(self.capture)
            },
            Rung(name: "idle", band: .idle) { _ in },
        ]
    }

    // MARK: - What is compared

    private struct Values: Equatable, CustomStringConvertible {
        var winner: NotchBand
        var form: NotchForm
        var width: NotchSurfaceWidth
        var viewClicks: Bool
        var windowClicks: Bool
        var occupied: Bool
        var expanded: Bool

        var description: String {
            "winner \(winner), \(form), \(width), view clicks \(viewClicks), window clicks \(windowClicks), "
                + "occupied \(occupied), expanded \(expanded)"
        }
    }

    private func table(_ state: AppState) -> Values {
        let band = state.notchBand
        return Values(
            winner: band, form: band.form(in: state), width: band.width,
            viewClicks: band.isInteractive(in: state), windowClicks: state.notchWindowTakesClicks,
            occupied: state.notchIsOccupied, expanded: band.isExpanded(in: state))
    }

    /// Builds a state from the rungs, in order, and holds the table against the old copy. Returns
    /// the exceptions the state exercised, and appends a line to `problems` for each mismatch.
    private func check(
        _ rungs: [Rung], hidePillWhenIdle: Bool, problems: inout [String]
    ) -> Set<NotchBand.Exception> {
        let state = AppState()
        state.hidePillWhenIdle = hidePillWhenIdle
        for rung in rungs { rung.apply(state) }
        let label = rungs.map(\.name).joined(separator: " + ")
            + (hidePillWhenIdle ? " (hidden at idle)" : "")
        let old = Legacy(state: state).values
        let new = table(state)
        if old != new { problems.append("\(label)\n    old: \(old)\n    new: \(new)") }

        var exercised = Set<NotchBand.Exception>()
        let tableForm = new.winner.row.form
        if old.form != tableForm {
            if NotchBand.Exception.deliveredBeatPullsBannerIntoRow.applies(in: state) {
                exercised.insert(.deliveredBeatPullsBannerIntoRow)
            } else {
                problems.append("\(label): the form differs from the table and no exception names it")
            }
        }
        if old.windowClicks != old.viewClicks {
            let named = NotchBand.Exception.windowOnly.filter { $0.applies(in: state) }
            if old.viewClicks || named.isEmpty {
                problems.append("\(label): the old lists disagree and no exception names it")
            }
            exercised.formUnion(named)
        }
        return exercised
    }

    private func report(_ problems: [String]) {
        XCTAssertEqual(problems.count, 0, "\(problems.count) mismatches:\n" + problems.prefix(12).joined(separator: "\n"))
    }

    // MARK: - Every rung, every pair

    func testEveryRungHasATestState() {
        XCTAssertEqual(Set(rungs.map(\.band)), Set(NotchBand.allCases))
    }

    func testEveryRungAloneWinsAsTheTableSaysAndMatchesTheOldChain() {
        var problems: [String] = []
        for rung in rungs {
            for hidden in [true, false] {
                _ = check([rung], hidePillWhenIdle: hidden, problems: &problems)
            }
            let state = AppState()
            rung.apply(state)
            XCTAssertEqual(state.notchBand, rung.band, rung.name)
        }
        report(problems)
    }

    func testEveryPairOfRungsMatchesTheOldChainInBothOrders() {
        var problems: [String] = []
        var exercised = Set<NotchBand.Exception>()
        let all = rungs
        for i in all.indices {
            for j in all.indices where j > i {
                for order in [[all[i], all[j]], [all[j], all[i]]] {
                    for hidden in [true, false] {
                        exercised.formUnion(check(order, hidePillWhenIdle: hidden, problems: &problems))
                    }
                }
            }
        }
        report(problems)
        // An exception that no pair reaches is stale: the table would be keeping an answer nobody asks for.
        XCTAssertEqual(exercised, Set(NotchBand.Exception.allCases))
    }

    // MARK: - The named exceptions

    private func state(_ names: [String]) -> AppState {
        let state = AppState()
        for name in names { rungs.first { $0.name == name }!.apply(state) }
        return state
    }

    func testTheDeliveredBeatPullsABannerIntoTheRow() {
        let s = state(["learned word", "delivered"])
        XCTAssertEqual(s.notchBand, .learned)
        XCTAssertEqual(NotchBand.learned.row.form, .band)
        XCTAssertEqual(Legacy(state: s).values.form, .row)
        XCTAssertEqual(s.notchBand.form(in: s), .row)
        XCTAssertTrue(NotchBand.Exception.deliveredBeatPullsBannerIntoRow.applies(in: s))
        XCTAssertEqual(state(["learned word"]).notchBand.form(in: state(["learned word"])), .band)
    }

    func testTheWindowTakesTheDayControlWhileABandHidesIt() {
        let s = state(["learned word", "day item with a control"])
        let old = Legacy(state: s).values
        XCTAssertTrue(old.windowClicks)
        XCTAssertFalse(old.viewClicks)
        XCTAssertFalse(s.notchBand.isInteractive(in: s))
        XCTAssertTrue(s.notchWindowTakesClicks)
        XCTAssertTrue(NotchBand.Exception.dayControlHiddenByBand.applies(in: s))
    }

    func testTheWindowTakesClicksForAnUndeliveredHintBehindAQuietBand() {
        for quiet in ["confirmation without a tap target", "day summary"] {
            let s = state([quiet, "undelivered"])
            let old = Legacy(state: s).values
            XCTAssertNotEqual(s.notchBand, .undelivered, quiet)
            XCTAssertTrue(old.windowClicks, quiet)
            XCTAssertFalse(old.viewClicks, quiet)
            XCTAssertFalse(s.notchBand.isInteractive(in: s), quiet)
            XCTAssertTrue(s.notchWindowTakesClicks, quiet)
            XCTAssertTrue(NotchBand.Exception.undeliveredHiddenByQuietBand.applies(in: s), quiet)
        }
    }

    func testTheWindowTakesClicksForTheBluetoothHintBehindAQuietBand() {
        for quiet in ["learned word", "cleanup ready"] {
            let s = state([quiet, "bluetooth"])
            let old = Legacy(state: s).values
            XCTAssertNotEqual(s.notchBand, .bluetooth, quiet)
            XCTAssertTrue(old.windowClicks, quiet)
            XCTAssertFalse(old.viewClicks, quiet)
            XCTAssertFalse(s.notchBand.isInteractive(in: s), quiet)
            XCTAssertTrue(s.notchWindowTakesClicks, quiet)
            XCTAssertTrue(NotchBand.Exception.bluetoothHiddenByQuietBand.applies(in: s), quiet)
        }
    }

    func testTheCrewAskIsPartOfTheAgentAskBand() {
        let s = state(["agent ask from Crew"])
        XCTAssertTrue(s.agents.askIsFromCrew)
        XCTAssertEqual(s.notchBand, .agentAsk)
        XCTAssertTrue(s.notchBand.isInteractive(in: s))
        XCTAssertTrue(s.notchIsOccupied)
    }

    // MARK: - The old code, verbatim

    /// A copy of the old `DictationPillContent` chain, `AppDelegate.setInteractive` list and
    /// `AppState.notchIsOccupied`, taken before the table replaced them. Do not edit it to follow
    /// the table: it is the reference. The one change is the term for the reminder-time prompt,
    /// which was deleted as dead code: nothing ever set `pendingReminderPrompt`.
    @MainActor
    private struct Legacy {
        let state: AppState
        let layout = NotchSurfaceLayout()
        let geometry = NotchGeometry(notchWidth: 200, notchHeight: 37.5, screenWidth: 1512)

        var isFailed: Bool {
            if case .failed = state.phase { return true }
            return false
        }

        var showDueReminder: Bool { !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && state.shouldShowDueReminderBanner }

        var showCommandConfirmation: Bool { !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && state.shouldShowCommandConfirmation }

        var showDaySummary: Bool { !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && !showCommandConfirmation && state.shouldShowDaySummary }

        var showApproval: Bool { state.approvals.pending != nil }

        var showAgentAsk: Bool { state.shouldShowAgentAsk }

        var showAgentGlance: Bool { !showAgentAsk && !showDraft && state.shouldShowAgentGlance }

        var showDraft: Bool { state.shouldShowAgentDraft }

        var showAgentWorking: Bool { !showAgentAsk && !showDraft && state.shouldShowAgentWorking }

        var showShedWorking: Bool {
            state.agents.shed.hasRunning && !bandIsBanner && !isFailed && state.download == nil
                && !state.shouldShowLiveTranscript && !state.shouldShowPolishedBeat
                && !state.shouldShowDeliveredBeat && !state.shouldShowReadyNotice
                && state.preparingEngine == nil && state.phase == .idle
        }

        var showAgentReply: Bool { !showAgentAsk && !showDraft && state.shouldShowAgentReply }

        var nowItem: NowItem? {
            guard state.nowSurfaceEnabled else { return nil }
            return state.now.item(capturing: holdsCapture)
        }

        var holdsCapture: Bool { state.meetings.holdsCapture }

        var showCaptureOnly: Bool {
            holdsCapture && !showShedWorking && !bandIsBanner && !isFailed && state.download == nil
                && !hasContent && !showsReadyNotice
        }

        var showAmbientOnly: Bool {
            nowItem != nil && !showShedWorking && !bandIsBanner && !isFailed && state.download == nil
                && !state.shouldShowLiveTranscript && !state.shouldShowPolishedBeat
                && !state.shouldShowDeliveredBeat && !state.shouldShowReadyNotice
                && state.preparingEngine == nil && state.phase == .idle
        }

        var showUndelivered: Bool { !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showCommandConfirmation && !showDaySummary && state.shouldShowUndeliveredBanner }

        var showAgentNudge: Bool { state.shouldShowAgentNudge }

        var showLearned: Bool { !showAgentNudge && !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && !showCommandConfirmation && !showDaySummary && !showUndelivered && state.shouldShowLearnedBanner }

        var showCleanupReady: Bool { !showAgentNudge && !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && !showCommandConfirmation && !showDaySummary && !showUndelivered && !showLearned && state.shouldShowCleanupReadyBanner }

        var showMeeting: Bool { !showAgentNudge && !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && !showCommandConfirmation && !showDaySummary && !showUndelivered && !showLearned && !showCleanupReady && state.shouldShowMeetingBanner }

        var showBanner: Bool { !showAgentNudge && !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && !showCommandConfirmation && !showDaySummary && !showUndelivered && !showLearned && !showCleanupReady && !showMeeting && state.shouldShowBluetoothBanner }

        var showReminder: Bool { !showAgentNudge && !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && !showCommandConfirmation && !showDaySummary && !showUndelivered && !showLearned && !showCleanupReady && !showMeeting && !showBanner && state.shouldShowReminder }

        var isNotchRow: Bool {
            if showAgentWorking || showShedWorking { return true }
            if showAmbientOnly || showCaptureOnly { return true }
            if showsReadyNotice { return false }
            guard bandIsDictation || isDeliveredBadge else { return false }
            return transcriptModel.isEmpty
        }

        var bandIsBanner: Bool {
            showApproval || showAgentAsk || showDraft || showAgentGlance || showAgentWorking || showAgentReply || showDueReminder || showCommandConfirmation || showDaySummary || showUndelivered
                || showAgentNudge || showLearned || showCleanupReady || showMeeting || showBanner || showReminder
        }

        var bandIsDictation: Bool {
            !bandIsBanner && !isFailed && state.download == nil
        }

        var activity: NotchActivity {
            return bandIsBanner ? .idle : NotchActivity.resolve(from: state)
        }

        var showsReadyNotice: Bool { activity == .readyNotice }

        var transcriptModel: NotchTranscriptModel {
            guard bandIsDictation,
                  state.shouldShowPolishedBeat,
                  let polished = state.polishedText
            else { return NotchTranscriptModel() }
            return .resolve(
                confirmed: polished,
                partial: "",
                width: NotchTranscriptRow.textWidth(
                    surfaceWidth: layout.surfaceWidth(for: geometry, .wide))
            )
        }

        var surfaceKind: NotchSurfaceWidth {
            if showApproval || showAgentAsk || showDraft || showAgentGlance || showAgentWorking
                || showAgentReply { return .wide }
            if showAmbientOnly || showShedWorking { return .wide }
            if showCaptureOnly { return .glyph }
            guard bandIsDictation, !showsReadyNotice else { return .banner }
            return .wide
        }

        var isDeliveredBadge: Bool {
            !state.shouldShowLiveTranscript
                && !state.shouldShowPolishedBeat
                && state.preparingEngine == nil
                && state.shouldShowDeliveredBeat
        }

        var isExpanded: Bool {
            if showApproval
                || showAgentAsk
                || showDraft
                || showAgentGlance
                || showAgentWorking
                || showAgentReply
                || showDueReminder || showCommandConfirmation || showDaySummary || showUndelivered
                || showAgentNudge || showLearned || showCleanupReady || showMeeting || showBanner || showReminder
                || state.shouldShowDeliveredBeat || state.shouldShowLiveTranscript
                || state.shouldShowPolishedBeat || showsReadyNotice { return true }
            if showAmbientOnly || showShedWorking || showCaptureOnly { return true }
            guard hasContent else { return false }
            if state.phase == .idle && state.hidePillWhenIdle { return false }
            return true
        }

        var hasContent: Bool {
            if showAmbientOnly { return true }
            if state.download != nil || state.preparingEngine != nil { return true }
            if state.shouldShowDeliveredBeat { return true }
            if state.shouldShowLiveTranscript || state.shouldShowPolishedBeat { return true }
            switch state.phase {
            case .recording, .preparingModels, .stopping, .failed: return true
            case .idle: return false
            }
        }

        var ambientSlotExists: Bool { nowItem != nil && (isNotchRow || showAmbientOnly) }

        var hasAnswerDocument: Bool {
            showDaySummary && state.shouldShowExpandedAnswer && state.activeDaySummary?.headline != nil
        }

        /// `DictationPillContent`'s `.allowsHitTesting` list.
        var viewClicks: Bool {
            showApproval || showAgentAsk || showDraft || showAgentGlance || showAgentReply || showAgentWorking
                || showAgentNudge || showMeeting || showBanner
                || (showCommandConfirmation && state.commandConfirmationTarget != .none)
                || showUndelivered || showDueReminder || hasAnswerDocument
                || (ambientSlotExists && state.ambientRowTakesClicks)
        }

        /// `AppDelegate`'s `setInteractive` list.
        var windowClicks: Bool {
            state.ambientRowTakesClicks
                || state.approvals.pending != nil
                || state.shouldShowAgentDraft
                || state.shouldShowAgentNudge
                || state.shouldShowAgentAsk
                || state.shouldShowAgentGlance
                || state.shouldShowAgentReply
                || state.shouldShowAgentWorking
                || state.shouldShowBluetoothBanner
                || state.shouldShowMeetingBanner
                || (state.shouldShowCommandConfirmation && state.commandConfirmationTarget != .none)
                || state.shouldShowDueReminderBanner
                || state.shouldShowUndeliveredBanner
                || state.shouldShowExpandedAnswer
        }

        /// `AppState.notchIsOccupied`.
        var occupied: Bool {
            if state.phase != .idle { return true }
            if state.download != nil || state.preparingEngine != nil { return true }
            if state.approvals.pending != nil || state.shouldShowAgentDraft { return true }
            if state.shouldShowAgentAsk || state.shouldShowAgentGlance || state.shouldShowAgentWorking
                || state.shouldShowAgentReply { return true }
            return state.shouldShowDueReminderBanner
                || state.shouldShowCommandConfirmation
                || state.shouldShowDaySummary
                || state.shouldShowBluetoothBanner
                || state.shouldShowMeetingBanner
                || state.shouldShowUndeliveredBanner
                || state.shouldShowAgentNudge
                || state.shouldShowLearnedBanner
                || state.shouldShowCleanupReadyBanner
                || state.shouldShowReminder
                || state.shouldShowDeliveredBeat
                || state.shouldShowLiveTranscript
                || state.shouldShowPolishedBeat
        }

        /// The band the old view drew, in the order of its `band` builder.
        var winner: NotchBand {
            if showApproval { return .approval }
            if showAgentAsk { return .agentAsk }
            if showDraft { return .draft }
            if showAgentWorking { return .agentWorking }
            if showAgentReply { return .agentReply }
            if showAgentGlance { return .agentGlance }
            if showDueReminder { return .dueReminder }
            if showCommandConfirmation { return .commandConfirmation }
            if showDaySummary { return .daySummary }
            if showAgentNudge { return .agentNudge }
            if showUndelivered { return .undelivered }
            if showLearned { return .learned }
            if showCleanupReady { return .cleanupReady }
            if showMeeting { return .meeting }
            if showBanner { return .bluetooth }
            if showReminder { return .reminder }
            if showShedWorking { return .shedWorking }
            if showAmbientOnly { return .ambient }
            if showCaptureOnly { return .captureOnly }
            // `DictationStatusView`'s branches.
            switch activity {
            case .preparing: return state.download != nil ? .download : .preparing
            case .failed: return .failed
            case .polished: return .polished
            case .listening: return .listening
            case .polishing: return .polishing
            case .transcribing: return .transcribing
            case .delivered: return .delivered
            case .readyNotice: return .readyNotice
            case .idle: return .idle
            }
        }

        var values: Values {
            Values(
                winner: winner, form: isNotchRow ? .row : .band, width: surfaceKind,
                viewClicks: viewClicks, windowClicks: windowClicks, occupied: occupied,
                expanded: isExpanded)
        }
    }
}
