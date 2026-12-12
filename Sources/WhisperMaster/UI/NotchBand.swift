import Foundation

/// The one thing the notch surface carries right now.
///
/// The cases are in ladder order, highest first, and `AppState.notchBand` resolves them once:
/// the first case that is raised wins. A band never says what sits above it. The banners come
/// first, each raised by its own `AppState.shouldShow*` test, which keeps whatever extra
/// suppression it needs. Below them the dictation line follows `NotchActivity.resolve`, which
/// stays the one ladder for that line. The three bands at rest and `idle` come last.
///
/// Form, width, clicks, hover and expansion are one table (`row`), and a switch over every case
/// builds it, so a new band cannot join the ladder and miss a list. The continuous width (the
/// state word, the expanded reply) stays in `NotchSurfaceLayout`.
///
/// A Crew ask is part of `agentAsk`: `AppState.shouldShowAgentAsk` reads `activeAsk`, which holds
/// a coding-agent, a Shed or a Crew card.
///
/// `meetingStop` is the one banner that a click raises, on the meeting dot (`NotchCaptureMarks`). It
/// sits directly below the two consent cards, because those have a caller suspended behind them.
enum NotchBand: CaseIterable {
    // Banners.
    case approval, agentAsk, meetingStop, draft, agentGlance, agentWorking, agentReply
    case dueReminder, commandConfirmation, daySummary, cancelled, undelivered
    case agentNudge, learned, cleanupReady, meeting, bluetooth, reminder
    // The dictation line, in the order of `NotchActivity.resolve`.
    case download, failed, polished, listening, polishing, preparing, transcribing, delivered, readyNotice
    // At rest.
    case shedWorking, ambient, captureOnly, idle
}

/// Whether the surface draws in the menu-bar row or in a band that hangs below the notch.
enum NotchForm { case row, band }

extension NotchBand {
    /// How a band takes clicks while it wins.
    enum Clicks {
        case never
        case always
        /// The command confirmation: only with a tap target.
        case whenTargeted
        /// The day summary: only when the answer is long and opens with Copy.
        case whenExpandedAnswer
        /// The dictation bar: only while it draws the x (`AppState.showsCaptureControls`).
        case whenCaptureControls
    }

    /// Whether the surface is dropped down while the band wins.
    enum Expansion {
        case always
        case never
        /// Progress and the engine wake-up: hidden at idle when the user chose `hidePillWhenIdle`.
        case unlessHiddenWhenIdle
    }

    struct Row {
        let isBanner: Bool
        let form: NotchForm
        let width: NotchSurfaceWidth
        let clicks: Clicks
        let blocksHover: Bool
        let expansion: Expansion
    }

    private static func banner(
        form: NotchForm = .band, width: NotchSurfaceWidth = .banner, clicks: Clicks = .never
    ) -> Row {
        Row(isBanner: true, form: form, width: width, clicks: clicks, blocksHover: true, expansion: .always)
    }

    private static func line(
        _ form: NotchForm, _ width: NotchSurfaceWidth, blocksHover: Bool = true,
        expansion: Expansion = .always, clicks: Clicks = .never
    ) -> Row {
        Row(isBanner: false, form: form, width: width, clicks: clicks, blocksHover: blocksHover,
            expansion: expansion)
    }

    /// The table. Hover is blocked by every band but the ready notice and the three at rest:
    /// the hover panel opens over those.
    var row: Row {
        switch self {
        // Cards and panels take the bar: the approval and agent cards carry three buttons beside an
        // unbounded payload, the reply and the draft are a tower of short lines at banner width.
        // The approval card has a caller suspended behind it, so it is always expanded: it was once
        // on screen only because `isPolishing` held the band open, and a card raised outside that
        // window left a write waiting on a question nobody saw.
        case .approval, .agentAsk, .draft, .agentGlance, .agentReply:
            Self.banner(width: .wide, clicks: .always)
        // An agent mid-turn takes the resting form of a dictation (caption in one wing, orb in the
        // other), because a dropped band put a slab of empty black under the bezel. The row carries
        // the stop button. Without a click the window stays click-through and the click falls to
        // whatever menu-bar item sits behind the band.
        case .agentWorking:
            Self.banner(form: .row, width: .wide, clicks: .always)
        // A title and two buttons on one line. The banner width cannot hold them.
        case .meetingStop:
            Self.banner(width: .wide, clicks: .always)
        // The nudge is a pointer to another session, so it has to be tappable.
        case .dueReminder, .cancelled, .undelivered, .agentNudge, .meeting, .bluetooth:
            Self.banner(clicks: .always)
        // A confirmation that is only news ("Heard nothing") takes no click, so the menu bar
        // behind it keeps them.
        case .commandConfirmation:
            Self.banner(clicks: .whenTargeted)
        case .daySummary:
            Self.banner(clicks: .whenExpandedAnswer)
        case .learned, .cleanupReady, .reminder:
            Self.banner()
        case .download:
            Self.line(.band, .banner, expansion: .unlessHiddenWhenIdle)
        case .preparing:
            Self.line(.row, .wide, expansion: .unlessHiddenWhenIdle)
        case .failed:
            Self.line(.band, .banner)
        case .polished:
            Self.line(.band, .wide)
        // The delivered beat keeps the bar's row: a `.glyph` badge put the check behind the housing.
        // The live bar takes a click only while it draws the x.
        case .listening:
            Self.line(.row, .wide, clicks: .whenCaptureControls)
        case .polishing, .transcribing, .delivered:
            Self.line(.row, .wide)
        // A sentence, too long for a wing: it drops a band.
        case .readyNotice:
            Self.line(.band, .banner, blocksHover: false)
        // The day, an agent and a capture are not the dictation indicator, so `hidePillWhenIdle` does
        // not govern them (their expansion is `.always`). The day needs the bar: at banner width its
        // title runs under the housing. At rest the capture mark is one dot on a badge.
        case .shedWorking, .ambient:
            Self.line(.row, .wide, blocksHover: false)
        case .captureOnly:
            Self.line(.row, .glyph, blocksHover: false)
        case .idle:
            Self.line(.row, .wide, blocksHover: false, expansion: .never)
        }
    }

    var isBanner: Bool { row.isBanner }

    /// A band at rest. The wing mark of a run ends here (`NotchWingHold`), so the day row keeps its own width.
    var isAtRest: Bool { [.shedWorking, .ambient, .captureOnly, .idle].contains(self) }
    var width: NotchSurfaceWidth { row.width }

    private static let banners = allCases.filter(\.isBanner)

    // MARK: - Resolving

    /// The test that raises a banner. Its own `shouldShow*` carries the suppression by the
    /// bands above it, so none is written here.
    @MainActor
    fileprivate func isRaised(in state: AppState) -> Bool {
        switch self {
        case .approval: state.approvals.pending != nil
        case .agentAsk: state.shouldShowAgentAsk
        case .meetingStop: state.shouldShowMeetingStop
        case .draft: state.shouldShowAgentDraft
        case .agentGlance: state.shouldShowAgentGlance
        case .agentWorking: state.shouldShowAgentWorking
        case .agentReply: state.shouldShowAgentReply
        case .dueReminder: state.shouldShowDueReminderBanner
        case .commandConfirmation: state.shouldShowCommandConfirmation
        case .daySummary: state.shouldShowDaySummary
        case .cancelled: state.shouldShowCancelled
        case .undelivered: state.shouldShowUndeliveredBanner
        case .agentNudge: state.shouldShowAgentNudge
        case .learned: state.shouldShowLearnedBanner
        case .cleanupReady: state.shouldShowCleanupReadyBanner
        case .meeting: state.shouldShowMeetingBanner
        case .bluetooth: state.shouldShowBluetoothBanner
        case .reminder: state.shouldShowReminder
        default: false
        }
    }

    /// What is left when no banner is raised: the dictation line, then the bands at rest.
    @MainActor
    fileprivate static func beneathTheBanners(in state: AppState) -> NotchBand {
        switch NotchActivity.resolve(from: state) {
        case .preparing: return state.download != nil ? .download : .preparing
        case .failed: return .failed
        case .polished: return .polished
        case .listening: return .listening
        case .polishing: return .polishing
        case .transcribing: return .transcribing
        case .delivered: return .delivered
        case .readyNotice: return .readyNotice
        case .idle:
            if state.agents.shed.hasRunning { return .shedWorking }
            let holdsCapture = state.meetings.holdsCapture
            // A capture shows the next item behind its dot; with none, the dot stands alone.
            if state.nowSurfaceEnabled, state.now.item(capturing: holdsCapture) != nil { return .ambient }
            return holdsCapture ? .captureOnly : .idle
        }
    }

    @MainActor
    static func resolve(in state: AppState) -> NotchBand {
        banners.first { $0.isRaised(in: state) } ?? beneathTheBanners(in: state)
    }

    // MARK: - What the table answers

    /// Where the band draws. A banner is a band, except that the old layout drew one in the row
    /// while the delivered beat was live (`Exception.deliveredBeatPullsBannerIntoRow`).
    @MainActor
    func form(in state: AppState) -> NotchForm {
        row.isBanner && row.form == .band && Exception.deliveredBeatPullsBannerIntoRow.applies(in: state)
            ? .row : row.form
    }

    /// Whether the window takes a click: the band's own content does, or the day item's control sits
    /// in the row it draws, or the pointer is on the meeting dot and the dot can open the stop band.
    @MainActor
    func isInteractive(in state: AppState) -> Bool {
        contentTakesClicks(in: state) || state.meetingDotTakesClick
    }

    /// The same answer without the dot. The view hit-tests its content with this, so a dot that takes a
    /// click does not make the black fill, or a banner that has no control, take one. The dot has its own
    /// target over the surface (`NotchMeetingDotTarget`).
    @MainActor
    func contentTakesClicks(in state: AppState) -> Bool {
        let own: Bool = switch row.clicks {
        case .always: true
        case .never: false
        case .whenTargeted: state.commandConfirmationTarget != .none
        case .whenExpandedAnswer: state.shouldShowExpandedAnswer
        case .whenCaptureControls: state.showsCaptureControls
        }
        return own || (state.ambientRowTakesClicks && form(in: state) == .row)
    }

    /// Whether the hover panel stays shut. No band reads `state` today. The parameter keeps the
    /// signature of `isInteractive(in:)`, so a band that needs the state adds no call-site change.
    @MainActor
    func blocksHover(in state: AppState) -> Bool { row.blocksHover }

    @MainActor
    func isExpanded(in state: AppState) -> Bool {
        switch row.expansion {
        case .always: true
        case .never: false
        case .unlessHiddenWhenIdle: !(state.phase == .idle && state.hidePillWhenIdle)
        }
    }

    // MARK: - Exceptions

    /// A place where the old lists disagreed with each other or with the band that won. Each keeps
    /// its old answer, so the move to one table changed no behaviour. `NotchBandTests` names each
    /// one and pins it. Whether to fix one is a decision for a later change.
    enum Exception: CaseIterable {
        /// The delivered beat is live under a banner. `isNotchRow` let that beat pull the banner
        /// into the menu-bar row, so the card drew at row height. Form only.
        case deliveredBeatPullsBannerIntoRow
        /// `setInteractive` read `ambientRowTakesClicks`, which does not know the form. The window
        /// takes clicks for the day item's control while a band form hides the control.
        case dayControlHiddenByBand
        /// The window read `shouldShowUndeliveredBanner`. A confirmation with no tap target or a
        /// short day summary wins the band, and the Copy button is not on screen. Window only.
        case undeliveredHiddenByQuietBand
        /// The same for the Bluetooth hint, hidden by the learned-word or cleanup-ready band.
        /// Window only.
        case bluetoothHiddenByQuietBand

        /// The exceptions only the window honours. The view's hit test never did.
        static let windowOnly: [Exception] = [
            .dayControlHiddenByBand, .undeliveredHiddenByQuietBand, .bluetoothHiddenByQuietBand,
        ]

        @MainActor
        func applies(in state: AppState) -> Bool {
            switch self {
            case .deliveredBeatPullsBannerIntoRow:
                !state.shouldShowLiveTranscript && !state.shouldShowPolishedBeat
                    && state.preparingEngine == nil && state.shouldShowDeliveredBeat
            case .dayControlHiddenByBand: state.ambientRowTakesClicks
            case .undeliveredHiddenByQuietBand: state.shouldShowUndeliveredBanner
            case .bluetoothHiddenByQuietBand: state.shouldShowBluetoothBanner
            }
        }
    }
}

extension AppState {
    /// The band the notch carries. Resolved from the state on each read, first match wins.
    var notchBand: NotchBand { NotchBand.resolve(in: self) }

    /// Whether the notch window takes clicks (`DictationPillWindow.setInteractive`). The band's own
    /// answer, plus the exceptions only the window honours.
    var notchWindowTakesClicks: Bool {
        notchBand.isInteractive(in: self)
            || NotchBand.Exception.windowOnly.contains { $0.applies(in: self) }
    }

    /// Whether a click on the meeting dot can open the stop band: a meeting records (one that is closing
    /// has nothing left to stop), no dictation, download or engine start holds the bar, and neither consent
    /// card is up. The target is drawn only while this holds.
    var canShowMeetingStop: Bool {
        meetings.isRecording && phase == .idle && download == nil && preparingEngine == nil
            && approvals.pending == nil && !shouldShowAgentAsk
    }

    /// The window takes the dot's click only while the pointer is on the dot. Elsewhere the menu bar keeps
    /// its clicks for the whole meeting, and the hover panel does not open over the dot.
    var meetingDotTakesClick: Bool { pointerOnMeetingDot && canShowMeetingStop }

    /// The stop band is open and within its 8 s.
    var shouldShowMeetingStop: Bool {
        guard let at = meetingStopAt else { return false }
        return canShowMeetingStop && AppClock.now.timeIntervalSince(at) < Self.meetingStopWindow
    }

    /// A click on the dot: the band opens, and a second click closes it. A click the band cannot answer
    /// is dropped, not queued, so it cannot open the band later.
    func toggleMeetingStop() {
        if notchBand == .meetingStop {
            closeMeetingStop()
        } else if canShowMeetingStop {
            meetingStopAt = AppClock.now
        }
    }

    func closeMeetingStop() { meetingStopAt = nil }

    /// "Stop and save notes": closes the band, then the one stop (`MeetingController.stopNotes`).
    func stopMeetingFromNotch() {
        closeMeetingStop()
        meetings.stopNotes()
    }

    /// "Show live notes": closes the band, then the existing live window path.
    func showLiveNotesFromNotch() {
        closeMeetingStop()
        meetings.showLiveWindow()
    }

    /// A banner on a clock: its `at` stamp, its window, how long it may wait hidden, and what
    /// ends it.
    struct TimedBanner {
        let band: NotchBand
        let at: ReferenceWritableKeyPath<AppState, Date?>
        let window: @MainActor (AppState) -> TimeInterval
        /// Hidden longer than this, the banner is dropped. Nil: never dropped.
        let dropAfter: TimeInterval?
        let clear: @MainActor (AppState) -> Void
    }

    /// The banners the hold rule covers. A new timed band is one entry.
    static let timedBanners: [TimedBanner] = [
        // Never dropped: the person set it for this moment, and the band is its whole delivery.
        TimedBanner(band: .dueReminder, at: \.dueReminderAt, window: { $0.dueReminderWindow },
                    dropAfter: nil) {
            $0.dueReminder = nil
            $0.dueReminderAt = nil
            $0.dueReminderCompleted = false
        },
        TimedBanner(band: .commandConfirmation, at: \.commandConfirmationAt,
                    window: { $0.commandConfirmationWindow }, dropAfter: 30) {
            $0.commandConfirmation = nil
            $0.commandConfirmationAt = nil
        },
        // After 5 minutes its "next event" time is stale.
        TimedBanner(band: .daySummary, at: \.daySummaryAt, window: { $0.daySummaryWindow },
                    dropAfter: 5 * 60) {
            $0.activeDaySummary = nil
            $0.daySummaryAt = nil
            $0.daySummaryWasSpoken = false
        },
        // Never dropped: the words are the user's, and Keep is their way back. Only the band's clock
        // ends here. The words stay in `cancelledSlot` for 10 minutes.
        TimedBanner(band: .cancelled, at: \.cancelledAt, window: { _ in AppState.cancelledWindow },
                    dropAfter: nil) {
            $0.cancelledAt = nil
        },
        // One click asked for it. A dictation that hides it for more than 3 s has answered the question.
        TimedBanner(band: .meetingStop, at: \.meetingStopAt, window: { _ in AppState.meetingStopWindow },
                    dropAfter: 3) {
            $0.meetingStopAt = nil
        },
    ]

    /// The hold rule, run on the 0.5 s tick (`AppDelegate`). A timed banner that a higher band
    /// hides keeps its clock: its `at` moves with the time, so it shows its full window when it
    /// comes back, and it is dropped once it has waited longer than `dropAfter`. A clock that ran
    /// out on screen ends the banner. One that ran out between two ticks while it was hidden (the
    /// Mac slept) is still hidden, and the next tick asks the resolver again.
    func holdTimedBanners() {
        let now = AppClock.now
        // The cancelled words leave memory at 10 minutes, whether or not a band ever showed them.
        if cancelledSlot != nil, cancelledText == nil { cancelledSlot = nil }
        for banner in Self.timedBanners {
            let hiddenAt = timedBannerHiddenAt[banner.band]
            guard let at = self[keyPath: banner.at] else {
                if hiddenAt != nil { timedBannerHiddenAt[banner.band] = nil }
                continue
            }
            let clockOut = now.timeIntervalSince(at) >= banner.window(self)
            let hidden = clockOut ? hiddenAt != nil : notchBand != banner.band
            if !hidden {
                if hiddenAt != nil { timedBannerHiddenAt[banner.band] = nil }
                if clockOut { banner.clear(self) }
            } else if let limit = banner.dropAfter, now.timeIntervalSince(hiddenAt ?? now) > limit {
                timedBannerHiddenAt[banner.band] = nil
                banner.clear(self)
            } else {
                if hiddenAt == nil { timedBannerHiddenAt[banner.band] = now }
                self[keyPath: banner.at] = now
            }
        }
    }
}
