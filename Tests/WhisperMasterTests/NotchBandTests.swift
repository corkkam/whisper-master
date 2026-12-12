import XCTest
@testable import WhisperMaster

/// `NotchBand`: the one table, and the clock of the timed banners.
///
/// The notch used to decide what it showed in six places that were kept in step by hand: the
/// `show*` chain in `DictationPillContent`, `isNotchRow`, `surfaceKind`, `isExpanded`, the hit-test
/// list, the window's `setInteractive` list in `AppDelegate`, and `AppState.notchIsOccupied`. A
/// verbatim copy of that code was held against the table for every rung and every pair of rungs,
/// until the band timing change deleted it. What it proved stays here in the table's own terms:
/// what each rung alone gives (`alone`, taken from the old lists), and each place where the old
/// lists disagreed as a named `NotchBand.Exception`: every pair leaves the table only through one,
/// every exception is reached by a pair, and each is pinned by its own test.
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
            // The dot was clicked, so the band is open. A capture has to exist for the band to show.
            Rung(name: "meeting stop", band: .meetingStop) {
                $0.meetings.seedSessionForSnapshot(self.capture)
                $0.meetingStopAt = AppClock.now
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
            Rung(name: "cancelled", band: .cancelled) {
                $0.cancelledSlot = CancelledSlot(text: "Ship it", at: AppClock.now)
                $0.cancelledAt = AppClock.now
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
            // No held key keeps the bar open, so it draws the x and takes its click.
            Rung(name: "listening hands-free", band: .listening) {
                $0.phase = .recording
                $0.handsFreeActive = true
            },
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

    /// Builds a state from the rungs, in order. Returns its values and the exceptions it exercised,
    /// and appends a line to `problems` where the form leaves the table or the window leaves the
    /// band with no exception that names it.
    private func check(
        _ rungs: [Rung], hidePillWhenIdle: Bool, problems: inout [String]
    ) -> (Values, Set<NotchBand.Exception>) {
        let state = AppState()
        state.hidePillWhenIdle = hidePillWhenIdle
        for rung in rungs { rung.apply(state) }
        let label = rungs.map(\.name).joined(separator: " + ")
            + (hidePillWhenIdle ? " (hidden at idle)" : "")
        let values = table(state)

        var exercised = Set<NotchBand.Exception>()
        if values.form != values.winner.row.form {
            if NotchBand.Exception.deliveredBeatPullsBannerIntoRow.applies(in: state) {
                exercised.insert(.deliveredBeatPullsBannerIntoRow)
            } else {
                problems.append("\(label): the form differs from the table and no exception names it")
            }
        }
        if values.windowClicks != values.viewClicks {
            let named = NotchBand.Exception.windowOnly.filter { $0.applies(in: state) }
            if values.viewClicks || named.isEmpty {
                problems.append("\(label): the window and the band disagree and no exception names it")
            }
            exercised.formUnion(named)
        }
        return (values, exercised)
    }

    private func report(_ problems: [String]) {
        XCTAssertEqual(problems.count, 0, "\(problems.count) mismatches:\n" + problems.prefix(12).joined(separator: "\n"))
    }

    // MARK: - Every rung, every pair

    func testEveryRungHasATestState() {
        XCTAssertEqual(Set(rungs.map(\.band)), Set(NotchBand.allCases))
        XCTAssertEqual(Set(rungs.map(\.name)), Set(alone.keys))
    }

    /// What each rung alone gives, taken from the old lists before they were deleted: form, width,
    /// clicks (the band's and the window's agree for every rung alone), whether the notch is
    /// occupied, and whether the band drops down (`unless hidden`: not at idle with
    /// `hidePillWhenIdle`).
    private let alone: [String: String] = [
        "approval": "band wide clicks occupied expanded",
        "agent ask": "band wide clicks occupied expanded",
        "agent ask from Shed": "band wide clicks occupied expanded",
        "agent ask from Crew": "band wide clicks occupied expanded",
        "meeting stop": "band wide clicks occupied expanded",
        "draft": "band wide clicks occupied expanded",
        "agent glance": "band wide clicks occupied expanded",
        "agent working": "row wide clicks occupied expanded",
        "agent reply": "band wide clicks occupied expanded",
        "due reminder": "band banner clicks occupied expanded",
        "confirmation": "band banner clicks occupied expanded",
        "confirmation without a tap target": "band banner occupied expanded",
        "day summary": "band banner occupied expanded",
        "long answer": "band banner clicks occupied expanded",
        "undelivered": "band banner clicks occupied expanded",
        "cancelled": "band banner clicks occupied expanded",
        "agent nudge": "band banner clicks occupied expanded",
        "learned word": "band banner occupied expanded",
        "cleanup ready": "band banner occupied expanded",
        "meeting offer": "band banner clicks occupied expanded",
        "bluetooth": "band banner clicks occupied expanded",
        "gentle reminder": "band banner occupied expanded",
        "download": "band banner occupied expanded unless hidden",
        "failed": "band banner occupied expanded",
        "polished": "band wide occupied expanded",
        "listening": "row wide occupied expanded",
        "listening hands-free": "row wide clicks occupied expanded",
        "polishing": "row wide occupied expanded",
        "preparing the engine": "row wide occupied expanded unless hidden",
        "stopping": "row wide occupied expanded",
        "preparing models": "row wide occupied expanded",
        "delivered": "row wide occupied expanded",
        "ready notice": "band banner expanded",
        "Shed working": "row wide expanded",
        "day item with a control": "row wide clicks expanded",
        "day item without a control": "row wide expanded",
        // The dot takes a click only with the pointer on it (`meetingDotTakesClick`), so alone it takes none.
        "capture at rest": "row glyph expanded",
        "idle": "row wide",
    ]

    func testEveryRungAloneWinsAndGivesWhatTheOldListsGave() {
        var problems: [String] = []
        for rung in rungs {
            let (shown, _) = check([rung], hidePillWhenIdle: false, problems: &problems)
            let (hidden, _) = check([rung], hidePillWhenIdle: true, problems: &problems)
            XCTAssertEqual(shown.winner, rung.band, rung.name)
            XCTAssertEqual(shown.viewClicks, shown.windowClicks, rung.name)
            var words = ["\(shown.form)", "\(shown.width)"]
            if shown.viewClicks { words.append("clicks") }
            if shown.occupied { words.append("occupied") }
            if shown.expanded { words.append(hidden.expanded ? "expanded" : "expanded unless hidden") }
            XCTAssertEqual(words.joined(separator: " "), alone[rung.name], rung.name)
        }
        report(problems)
    }

    /// Both orders, because two rungs that seed the same agent controller build two states: the
    /// second seed replaces the first.
    func testEveryPairOfRungsLeavesTheTableOnlyThroughANamedException() {
        var problems: [String] = []
        var exercised = Set<NotchBand.Exception>()
        let all = rungs
        for i in all.indices {
            for j in all.indices where j > i {
                for order in [[all[i], all[j]], [all[j], all[i]]] {
                    for hidden in [true, false] {
                        exercised.formUnion(check(order, hidePillWhenIdle: hidden, problems: &problems).1)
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
        XCTAssertEqual(s.notchBand.form(in: s), .row)
        XCTAssertTrue(NotchBand.Exception.deliveredBeatPullsBannerIntoRow.applies(in: s))
        XCTAssertEqual(state(["learned word"]).notchBand.form(in: state(["learned word"])), .band)
    }

    func testTheWindowTakesTheDayControlWhileABandHidesIt() {
        let s = state(["learned word", "day item with a control"])
        XCTAssertFalse(s.notchBand.isInteractive(in: s))
        XCTAssertTrue(s.notchWindowTakesClicks)
        XCTAssertTrue(NotchBand.Exception.dayControlHiddenByBand.applies(in: s))
    }

    func testTheWindowTakesClicksForAnUndeliveredHintBehindAQuietBand() {
        for quiet in ["confirmation without a tap target", "day summary"] {
            let s = state([quiet, "undelivered"])
            XCTAssertNotEqual(s.notchBand, .undelivered, quiet)
            XCTAssertFalse(s.notchBand.isInteractive(in: s), quiet)
            XCTAssertTrue(s.notchWindowTakesClicks, quiet)
            XCTAssertTrue(NotchBand.Exception.undeliveredHiddenByQuietBand.applies(in: s), quiet)
        }
    }

    func testTheWindowTakesClicksForTheBluetoothHintBehindAQuietBand() {
        for quiet in ["learned word", "cleanup ready"] {
            let s = state([quiet, "bluetooth"])
            XCTAssertNotEqual(s.notchBand, .bluetooth, quiet)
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

    // MARK: - The meeting stop band

    func testTheMeetingStopBandSitsDirectlyBelowTheTwoConsentCards() {
        let ladder = NotchBand.allCases
        XCTAssertEqual(ladder.firstIndex(of: .meetingStop), ladder.firstIndex(of: .agentAsk)! + 1)
        XCTAssertEqual(ladder.firstIndex(of: .agentAsk), ladder.firstIndex(of: .approval)! + 1)
        for card in ["approval", "agent ask", "agent ask from Shed", "agent ask from Crew"] {
            XCTAssertNotEqual(state(["meeting stop", card]).notchBand, .meetingStop, card)
            XCTAssertNotEqual(state([card, "meeting stop"]).notchBand, .meetingStop, card)
        }
        for below in ["draft", "agent glance", "agent reply", "due reminder", "confirmation", "learned word"] {
            XCTAssertEqual(state(["meeting stop", below]).notchBand, .meetingStop, below)
        }
    }

    /// A dictation keeps the bar: the band yields to it and shows again when it ends.
    func testTheMeetingStopBandYieldsToADictation() {
        let s = state(["meeting stop"])
        s.phase = .recording
        XCTAssertNotEqual(s.notchBand, .meetingStop)
        XCTAssertEqual(s.notchBand, .listening)
        s.phase = .idle
        XCTAssertEqual(s.notchBand, .meetingStop)
    }

    func testTheMeetingStopBandNeedsACapture() {
        let s = AppState()
        s.meetingStopAt = AppClock.now
        XCTAssertNotEqual(s.notchBand, .meetingStop)
    }

    /// The dot is a click target of the row while it can open the band: the window takes clicks,
    /// and the band's own content (the black fill, the inert row parts) still does not.
    func testTheDotTakesTheClickAndTheRestOfTheSurfaceDoesNot() {
        let s = state(["capture at rest"])
        XCTAssertEqual(s.notchBand, .captureOnly)
        XCTAssertTrue(s.canShowMeetingStop)
        XCTAssertFalse(s.notchWindowTakesClicks, "the pointer is not on the dot: the menu bar keeps its clicks")
        s.setPointerOnMeetingDot(true)
        XCTAssertTrue(s.notchBand.isInteractive(in: s))
        XCTAssertTrue(s.notchWindowTakesClicks)
        XCTAssertFalse(s.notchBand.contentTakesClicks(in: s), "the view hit-tests the band's content without the dot")
        XCTAssertFalse(AppState().notchWindowTakesClicks, "no capture, no dot, a click-through window")
    }

    /// The window follows the dot on any band that lets it open the band.
    func testAnyBandBesideTheDotLeavesTheWindowTakingItsClick() {
        var seen = 0
        for rung in rungs {
            let s = AppState()
            rung.apply(s)
            s.meetings.seedSessionForSnapshot(capture)
            s.setPointerOnMeetingDot(true)
            guard s.canShowMeetingStop else { continue }
            seen += 1
            XCTAssertTrue(s.notchWindowTakesClicks, rung.name)
            XCTAssertTrue(s.notchBand.isInteractive(in: s), rung.name)
        }
        XCTAssertGreaterThan(seen, 10)
    }

    /// Where the click cannot open the band, the dot is not a target: the menu bar keeps its click.
    func testTheDotIsNotATargetWhereItCannotOpenTheBand() {
        for (names, why) in [(["capture at rest", "approval"], "a consent card"),
                             (["capture at rest", "agent ask"], "an agent ask"),
                             (["capture at rest", "listening"], "a dictation")] {
            let s = state(names)
            XCTAssertFalse(s.canShowMeetingStop, why)
            s.toggleMeetingStop()
            XCTAssertNil(s.meetingStopAt, "\(why): the click is not queued")
        }
        let dictating = state(["capture at rest", "listening"])
        dictating.setPointerOnMeetingDot(true)
        XCTAssertFalse(dictating.notchWindowTakesClicks)
        // A download or an engine start holds the bar, and the target is not drawn there.
        let downloading = state(["capture at rest"])
        downloading.download = ModelDownloadSnapshot(fractionCompleted: 0.5, detail: "")
        XCTAssertFalse(downloading.canShowMeetingStop)
        let preparing = state(["capture at rest"])
        preparing.preparingEngine = .slidingWindow
        XCTAssertFalse(preparing.canShowMeetingStop)
    }

    func testAClickOnTheDotOpensTheBandAndASecondClickClosesIt() {
        let s = state(["capture at rest"])
        s.toggleMeetingStop()
        XCTAssertEqual(s.notchBand, .meetingStop)
        s.toggleMeetingStop()
        XCTAssertEqual(s.notchBand, .captureOnly)
        XCTAssertNil(s.meetingStopAt)
    }

    /// Closed at 8 s on the 0.5 s tick, by the one hold rule, with no timer of its own.
    func testTheMeetingStopBandClosesAtEightSeconds() {
        XCTAssertEqual(AppState.meetingStopWindow, 8)
        XCTAssertTrue(AppState.timedBanners.contains { $0.band == .meetingStop })
        let s = state(["meeting stop"])
        tick(s, from: 0.5, to: 7.5)
        XCTAssertEqual(s.notchBand, .meetingStop)
        tick(s, from: 8, to: 8)
        XCTAssertNotEqual(s.notchBand, .meetingStop)
        XCTAssertNil(s.meetingStopAt)
    }

    /// A short dictation does not eat the 8 s: the band comes back with its full time.
    func testAMeetingStopBandThatADictationHidesKeepsItsClock() {
        let s = state(["meeting stop"])
        s.phase = .recording
        tick(s, from: 0, to: 2)
        s.phase = .idle
        XCTAssertEqual(s.notchBand, .meetingStop)
        tick(s, from: 2.5, to: 9.5)
        XCTAssertEqual(s.notchBand, .meetingStop)
        tick(s, from: 10, to: 10)
        XCTAssertNil(s.meetingStopAt)
    }

    /// The band was asked for with one click. Hidden for more than 3 s it is not a question any more.
    func testAMeetingStopBandHiddenForMoreThanThreeSecondsIsDropped() {
        let s = state(["meeting stop"])
        s.phase = .recording
        tick(s, from: 0, to: 3)
        XCTAssertNotNil(s.meetingStopAt)
        tick(s, from: 3.5, to: 3.5)
        XCTAssertNil(s.meetingStopAt)
        s.phase = .idle
        XCTAssertNotEqual(s.notchBand, .meetingStop)
    }

    // MARK: - Timing

    /// The window's clicks follow the band in the step that changes it, with no 0.5 s tick between.
    func testClicksChangeInTheSameStepAsTheBand() async {
        let s = AppState()
        let window = DictationPillWindow(state: s)
        XCTAssertFalse(window.takesClicks)

        s.bluetoothInputActive = true
        for _ in 0..<10 where !window.takesClicks { await Task.yield() }
        XCTAssertTrue(window.takesClicks, "the band that takes a click dropped, and the window did not follow")

        s.bluetoothInputActive = false
        for _ in 0..<10 where window.takesClicks { await Task.yield() }
        XCTAssertFalse(window.takesClicks, "the band retracted, and the window still takes the menu bar's clicks")
    }

    /// Runs the tick's hold rule every 0.5 s, from `from` to `to` seconds after `now`.
    private func tick(_ state: AppState, from: TimeInterval, to: TimeInterval) {
        for t in stride(from: from, through: to, by: 0.5) {
            AppClock.pinned = now.addingTimeInterval(t)
            state.holdTimedBanners()
        }
    }

    /// A reminder that comes due during a 30 s agent reply still shows its full 8 s afterward.
    func testAReminderDueDuringAnAgentReplyShowsItsFullTimeAfterward() {
        let s = state(["agent reply", "due reminder"])
        XCTAssertEqual(s.notchBand, .agentReply)
        XCTAssertFalse(s.canShowDueReminderBanner)
        tick(s, from: 0.5, to: 30)
        s.agents.closeGlance()
        XCTAssertEqual(s.notchBand, .dueReminder)
        tick(s, from: 30.5, to: 37.5)
        XCTAssertEqual(s.notchBand, .dueReminder)
        tick(s, from: 38, to: 38)
        XCTAssertNil(s.dueReminder)
    }

    /// A timed banner that a higher band hides keeps its clock, and shows its full time afterward.
    func testATimedBannerThatAHigherBandHidesKeepsItsClock() {
        let idle: (AppState) -> Void = { $0.phase = .idle }
        let closeAgent: (AppState) -> Void = { $0.agents.closeGlance() }
        let cases: [(banner: String, band: NotchBand, window: TimeInterval, hider: String, reveal: (AppState) -> Void)] = [
            ("due reminder", .dueReminder, AppState.dueReminderBannerDuration, "listening", idle),
            ("due reminder", .dueReminder, AppState.dueReminderBannerDuration, "agent glance", closeAgent),
            ("due reminder", .dueReminder, AppState.dueReminderBannerDuration, "agent working", closeAgent),
            ("confirmation", .commandConfirmation, AppState.commandConfirmationDuration, "listening", idle),
            ("day summary", .daySummary, AppState.daySummaryDuration, "listening", idle),
            ("cancelled", .cancelled, AppState.cancelledWindow, "listening", idle),
            ("cancelled", .cancelled, AppState.cancelledWindow, "agent glance", closeAgent),
        ]
        for c in cases {
            AppClock.pinned = now
            let s = state([c.hider, c.banner])
            let label = "\(c.banner) under \(c.hider)"
            XCTAssertNotEqual(s.notchBand, c.band, label)
            tick(s, from: 0.5, to: 20)
            c.reveal(s)
            XCTAssertEqual(s.notchBand, c.band, label)
            tick(s, from: 20.5, to: 20 + c.window - 0.5)
            XCTAssertEqual(s.notchBand, c.band, label)
            tick(s, from: 20 + c.window, to: 20 + c.window)
            XCTAssertNotEqual(s.notchBand, c.band, label)
        }
    }

    /// A command confirmation hidden for more than 30 s is dropped: it reports a moment that has passed.
    func testAConfirmationHiddenForMoreThan30sIsDropped() {
        let s = state(["listening", "confirmation"])
        tick(s, from: 0, to: 30)
        XCTAssertNotNil(s.commandConfirmation)
        tick(s, from: 30.5, to: 30.5)
        XCTAssertNil(s.commandConfirmation)
        s.phase = .idle
        XCTAssertNotEqual(s.notchBand, .commandConfirmation)
    }

    /// A day answer hidden for more than 5 minutes is dropped: its "next event" time is stale.
    func testADayAnswerHiddenForMoreThan5MinutesIsDropped() {
        let s = state(["listening", "day summary"])
        tick(s, from: 0, to: 300)
        XCTAssertNotNil(s.activeDaySummary)
        tick(s, from: 300.5, to: 300.5)
        XCTAssertNil(s.activeDaySummary)
        s.phase = .idle
        XCTAssertNotEqual(s.notchBand, .daySummary)
    }

    /// A hidden due reminder is never dropped, not after ten minutes and not across an hour the Mac
    /// slept with no tick. It shows its full 8 s once the notch is free.
    func testAHiddenDueReminderIsNeverDropped() {
        let s = state(["listening", "due reminder"])
        tick(s, from: 0, to: 600)
        tick(s, from: 4200, to: 4200)
        XCTAssertNotNil(s.dueReminder)
        s.phase = .idle
        XCTAssertEqual(s.notchBand, .dueReminder)
        tick(s, from: 4200.5, to: 4207.5)
        XCTAssertEqual(s.notchBand, .dueReminder)
        tick(s, from: 4208, to: 4208)
        XCTAssertNil(s.dueReminder)
    }
}
