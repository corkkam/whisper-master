import SwiftUI

/// The notch-anchored dictation surface.
///
/// A single black `NotchShape` wraps the physical notch — extending past it on
/// the left and right and hanging below in a thicker band that holds the
/// `DictationStatusView`. When there's something to show it extrudes downward
/// out of the notch; otherwise it retracts back up and disappears.
struct DictationPillContent: View {
    let state: AppState
    var geometry: NotchGeometry = .none
    var layout: NotchSurfaceLayout = NotchSurfaceLayout()
    /// Tap action for the command-confirmation and due-reminder banners — opens
    /// Settings → Notes & Reminders, so a spoken reminder's default time is one
    /// click from editable and a reminder that just fired is one click from done.
    var onOpenNotes: () -> Void = {}
    /// Tap action for a confirmation whose target is a System Settings pane
    /// (`NotchTapTarget.microphoneSettings`, `.soundSettings`). Injected for the same
    /// reason as `onCopyUndelivered`: the view stays AppKit-free.
    var onOpenSystemSettings: (NotchTapTarget) -> Void = { _ in }
    /// The undelivered banner's **Open Settings** when Accessibility is off.
    var onOpenAccessibility: () -> Void = {}
    /// Puts the transcript that couldn't be pasted on the clipboard — the Copy
    /// button on the undelivered hint. Injected so the view stays AppKit-free;
    /// the owner reads the current (possibly polished) text itself.
    var onCopyUndelivered: () -> Void = {}
    /// Puts a long assistant answer on the clipboard — the Copy on its expanded band.
    /// Injected for the same reason as `onCopyUndelivered`.
    var onCopyAnswer: () -> Void = {}
    /// Replace (or Insert), Copy and dismiss on the draft band. The owner types the
    /// text, so the view stays AppKit-free.
    var onDraft: (NotchDraftBanner.Action) -> Void = { _ in }
    /// Ticks the due reminder off — or puts it back, if it's already ticked. The
    /// owner holds the pre-tick snapshot needed to undo, so the view just asks.
    var onToggleDueReminder: () -> Void = {}
    /// Ticks the ambient reminder off from the leading slot. Separate from
    /// `onToggleDueReminder`, which answers the *banner* for a reminder that has
    /// fired — this one is a row that is merely late, and it does not un-tick
    /// (the row simply stops being the most relevant thing and leaves).
    var onCompleteNowReminder: (UUID) -> Void = { _ in }
    /// Opens a meeting's conference link. Injected so the view stays AppKit-free.
    var onJoin: (URL) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A failed session gets its own taller band to fit the reason line.
    private var isFailed: Bool {
        if case .failed = state.phase { return true }
        return false
    }

    /// A reminder that has come due — the app's own scheduled alert, which lands
    /// here rather than in Notification Centre. Outranks every hint below it: the
    /// user set it for a moment, and this band is the whole of its delivery.
    /// (`AppState.canShowDueReminderBanner` already yields it to the approval card
    /// and the undelivered hint, and pauses its clock while it does.)
    private var showDueReminder: Bool { !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && state.shouldShowDueReminderBanner }

    /// The "note saved / reminder set" confirmation after a spoken command routed
    /// into Notes & Reminders — highest priority, since the paste was suppressed
    /// and this is the user's only feedback that the words went somewhere.
    private var showCommandConfirmation: Bool { !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && state.shouldShowCommandConfirmation }

    /// The "what's my day" answer — the immediate result of a connector query the
    /// user just asked for. Just under the command confirmation.
    private var showDaySummary: Bool { !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && !showCommandConfirmation && state.shouldShowDaySummary }

    /// The "nowhere to paste" hint — the immediate consequence of a dictation
    /// that had no target field.
    /// A write awaiting consent outranks every other banner. Burying a consent card
    /// under a day summary would either lose the write to its timeout or, worse, train
    /// the user to dismiss cards they never read.
    private var showApproval: Bool { state.approvals.pending != nil }

    /// A coding agent holding a turn open on a question. Directly below the connector
    /// approval and above everything else, because it is the same kind of thing: a
    /// caller suspended behind a card. It yields to the connector card because that
    /// one denies itself on a timeout, so it is the one that must not wait.
    private var showAgentAsk: Bool { state.shouldShowAgentAsk }

    /// The surface the user opened with a tap of the agent key: the session list, or
    /// one session's tail once they went in.
    private var showAgentGlance: Bool { !showAgentAsk && !showDraft && state.shouldShowAgentGlance }

    /// Text the assistant wrote for the front app, waiting on a tap. Directly below
    /// the two cards with a caller suspended behind them, because it is consent too:
    /// the tap is what types it. `AppState.shouldShowAgentDraft` already yields it
    /// to both.
    private var showDraft: Bool { state.shouldShowAgentDraft }

    /// The draft's text column, at the bar's width: the band takes `.wide`.
    private var draftBodyWidth: CGFloat {
        NotchDraftBanner.bodyWidth(surfaceWidth: layout.surfaceWidth(for: geometry, .wide))
    }

    /// A revealed session mid-turn: the slim row, not the panel. See
    /// `AppState.shouldShowAgentWorking` for why a running turn must not hold a
    /// panel-height band open.
    private var showAgentWorking: Bool { !showAgentAsk && !showDraft && state.shouldShowAgentWorking }

    /// A Shed agent mid-turn: harness glyph in the left wing, orb in the right. Only
    /// when nothing else owns the band, and it never takes clicks, so the hover panel
    /// still opens over it.
    private var showShedWorking: Bool {
        state.agents.shed.hasRunning && !bandIsBanner && !isFailed && state.download == nil
            && !state.shouldShowLiveTranscript && !state.shouldShowPolishedBeat
            && !state.shouldShowDeliveredBeat && !state.shouldShowReadyNotice
            && state.preparingEngine == nil && state.phase == .idle
    }

    /// The finished turn's answer, as one banner line.
    private var showAgentReply: Bool { !showAgentAsk && !showDraft && state.shouldShowAgentReply }

    /// The agent sessions shown as context under the question. Resolved here as well
    /// as in the panel because the band's thickness depends on whether there are any.
    private var otherAgentSessions: [AgentSession] {
        NotchAgentPanel.otherSessions(
            in: state.agents.sessions, askingRepo: state.agents.askingRepo)
    }

    /// The finished reply, parsed once per render. Both the band's thickness and its
    /// width are decided from it, and re-parsing for each would be the same string
    /// walked three times a frame.
    private var replyDocument: AgentReplyDocument? {
        guard showAgentReply, state.agents.replyExpanded,
              let reply = state.agents.lastReply
        else { return nil }
        return AgentReplyDocument.parse(state.agents.lastReplyRaw ?? reply)
    }

    /// The full width of the expanded reply. Every column is derived from this one
    /// number, and the height is measured from the same derivation — measuring at an
    /// assumed width while rendering at another is what produced the skinny
    /// over-wrapped tower. The rung follows the reply: prose gets a reading measure,
    /// grids and runs get the console.
    private var expandedReplyWidth: CGFloat {
        layout.expandedReplySurfaceWidth(
            for: geometry,
            console: replyDocument.map {
                NotchAgentReplyExpanded.Layout.wantsConsole(
                    document: $0,
                    toolCount: state.agents.log.currentTurnTools.count,
                    changedCount: state.agents.changeSet.editedPaths.count)
            } ?? false)
    }

    /// A long assistant answer, parsed for the same expanded reply the coding agent's
    /// turn uses, Copy included. Nil when the answer fits the one-line band.
    private var answerDocument: AgentReplyDocument? {
        guard showDaySummary, state.shouldShowExpandedAnswer,
              let answer = state.activeDaySummary?.headline
        else { return nil }
        return AgentReplyDocument.parse(answer)
    }

    private var expandedAnswerWidth: CGFloat {
        layout.expandedReplySurfaceWidth(
            for: geometry,
            console: answerDocument.map {
                NotchAgentReplyExpanded.Layout.wantsConsole(
                    document: $0, toolCount: 0, changedCount: 0)
            } ?? false)
    }

    /// The one ambient thing worth the bezel, or nil for a dark leading slot.
    ///
    /// **The lowest rung there is.** It is drawn only in the *row* form, so any
    /// banner that drops the band takes the whole surface and the day steps aside
    /// without a rule of its own — it is not in `bandIsBanner`, not in
    /// `notchIsOccupied`, and it never delays or outranks anything. `NowStore`
    /// already returns nil when there is nothing inside a horizon, so the common
    /// answer here is nil and the notch stays dark.
    private var nowItem: NowItem? {
        // While a capture holds the leading wing the item is the next rung, and the
        // recording dot is its prefix (`NotchCaptureMarks`). A meeting that is running is
        // not named then: you are in a call.
        guard state.nowSurfaceEnabled else { return nil }
        return state.now.item(capturing: holdsCapture)
    }

    /// A capture session exists (`MeetingController.holdsCapture`). The notch shows it
    /// whatever else it holds, and `hidePillWhenIdle` and `nowSurfaceEnabled` do not
    /// govern it. Not in `bandIsBanner`, `notchIsOccupied` or any click path: it is a mark,
    /// not a band, and the hover panel still opens over it.
    private var holdsCapture: Bool { state.meetings.holdsCapture }

    /// The notch at rest during a capture: the meeting mark and nothing else. A `.glyph`
    /// row with no orb, because nothing is running that an orb could claim. Every other
    /// state keeps its own form and the leading mark rides in its leading wing.
    private var showCaptureOnly: Bool {
        holdsCapture && !showShedWorking && !bandIsBanner && !isFailed && state.download == nil
            && !hasContent && !showsReadyNotice
    }

    /// Whether the leading mark owns the leading wing of a row, so the row views leave
    /// it empty and draw their state word as the chip. In a band form the mark sits in
    /// the dead-zone row above the band, and the band is untouched.
    private var leadingWingTaken: Bool { holdsCapture && isNotchRow }

    /// Whether the ambient row is the *only* thing on the surface — the notch at
    /// rest with a meeting coming up. Its own branch because there is no orb and
    /// no state word to draw beside it.
    private var showAmbientOnly: Bool {
        nowItem != nil && !showShedWorking && !bandIsBanner && !isFailed && state.download == nil
            && !state.shouldShowLiveTranscript && !state.shouldShowPolishedBeat
            && !state.shouldShowDeliveredBeat && !state.shouldShowReadyNotice
            && state.preparingEngine == nil && state.phase == .idle
    }

    /// Whether a camera housing sits between the wings. In the day-only form it decides two things. With a housing, the moment word rides the trailing wing so the title gets the whole leading wing. With none, the title is not capped at a wing, because no hardware needs the gap.
    /// Reads `geometry` only, never `ambientSlot`, `ambientLabel`, `stateLabel` or `extraWing`: that loop is a stack overflow.
    private var housingSeparatesWings: Bool { geometry.hasNotch }

    /// The leading slot, wired up. Nil in every band form, so a dropped banner is
    /// never asked to find room for it.
    private var ambientSlot: NotchAmbientSlot? {
        guard let nowItem, isNotchRow || showAmbientOnly else { return nil }
        return NotchAmbientSlot(
            item: nowItem,
            now: now,
            maxWidth: showAmbientOnly && !housingSeparatesWings ? nil : rowLabelMaxWidth,
            onToggle: nowItem.reminderID.map { id in { onCompleteNowReminder(id) } },
            // A click on Join also hides the event for the rest of it. The hidden set is
            // on `NowStore`, because `reposition()` replaces this view.
            onJoin: { url in
                onJoin(url)
                state.now.hideJoined(nowItem)
            })
    }

    /// Whether the ambient row is showing something clickable, which is the only
    /// reason the surface takes clicks while it is up. The predicate lives on
    /// `AppState` so the window's own interactivity guard reads the same answer.
    private var ambientHasControl: Bool {
        ambientSlot != nil && state.ambientRowTakesClicks
    }

    /// Read once per render rather than held: the elapsed labels in the context row
    /// only need to be right each time the band repaints, and a stored clock here
    /// would be a second thing to keep ticking.
    private var now: Date { AppClock.now }

    private var showUndelivered: Bool { !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showCommandConfirmation && !showDaySummary && state.shouldShowUndeliveredBanner }

    /// Another session needs a permission, or finished while you were looking
    /// elsewhere. Below every band that carries consent, a schedule, or text that
    /// would otherwise be lost — this is only news.
    private var showAgentNudge: Bool { state.shouldShowAgentNudge }

    /// The "learned a word" confirmation — just under the undelivered hint.
    private var showLearned: Bool { !showAgentNudge && !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && !showCommandConfirmation && !showDaySummary && !showUndelivered && state.shouldShowLearnedBanner }

    /// The one-shot "smart cleanup is ready" confirmation — just under the
    /// learned hint. (Model download *progress* never appears here.)
    private var showCleanupReady: Bool { !showAgentNudge && !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && !showCommandConfirmation && !showDaySummary && !showUndelivered && !showLearned && state.shouldShowCleanupReadyBanner }

    /// A call just started ("take notes?") or a meeting's notes were just filed.
    /// Above the Bluetooth hint: the offer is only useful in the first seconds of
    /// a call, and it retracts on its own.
    private var showMeeting: Bool { !showAgentNudge && !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && !showCommandConfirmation && !showDaySummary && !showUndelivered && !showLearned && !showCleanupReady && state.shouldShowMeetingBanner }

    /// The Bluetooth-mic hint takes precedence over the dictation indicator and
    /// uses a taller band to fit its text + button.
    private var showBanner: Bool { !showAgentNudge && !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && !showCommandConfirmation && !showDaySummary && !showUndelivered && !showLearned && !showCleanupReady && !showMeeting && state.shouldShowBluetoothBanner }

    /// A gentle reminder — lower priority than the hints above, shown only when
    /// idle (`AppState.shouldShowReminder` already gates that).
    private var showReminder: Bool { !showAgentNudge && !showApproval && !showAgentAsk && !showDraft && !showAgentGlance && !showAgentWorking && !showAgentReply && !showDueReminder && !showCommandConfirmation && !showDaySummary && !showUndelivered && !showLearned && !showCleanupReady && !showMeeting && !showBanner && state.shouldShowReminder }

    private var bandThickness: CGFloat {
        if showApproval, let approval = state.approvals.pending {
            return NotchApprovalBanner.thickness(for: approval, banner: layout.bannerThickness)
        }
        if showAgentAsk, let ask = state.agents.activeAsk {
            return NotchAgentPanel.thickness(
                for: ask, otherSessions: otherAgentSessions.count,
                banner: layout.bannerThickness)
        }
        if showDraft, let draft = state.agentDraft {
            return NotchDraftBanner.thickness(for: draft, bodyWidth: draftBodyWidth)
        }
        if showAgentReply {
            guard let document = replyDocument else { return layout.bannerThickness }
            return NotchAgentReplyExpanded.thickness(
                for: document,
                prompt: state.agents.log.lastUserPrompt,
                toolCount: state.agents.log.currentTurnTools.count,
                changedCount: state.agents.changeSet.editedPaths.count,
                surfaceWidth: expandedReplyWidth,
                geometry: geometry)
        }
        if showAgentGlance {
            return NotchAgentGlance.listThickness(sessionCount: state.agents.sessions.count)
        }
        if showAmbientOnly { return layout.bottomThickness }
        if showDueReminder { return layout.dueReminderThickness }
        if showCommandConfirmation { return layout.commandConfirmationThickness }
        if let answerDocument {
            return NotchAgentReplyExpanded.thickness(
                for: answerDocument, prompt: state.activeDaySummary?.question,
                toolCount: 0, changedCount: 0,
                surfaceWidth: expandedAnswerWidth, geometry: geometry)
        }
        if showDaySummary { return layout.daySummaryThickness }
        if showUndelivered { return layout.undeliveredThickness }
        if showAgentNudge { return layout.commandConfirmationThickness }
        if showLearned { return layout.learnedThickness }
        if showCleanupReady { return layout.cleanupReadyThickness }
        if showMeeting || showBanner { return layout.bannerThickness }
        if showReminder { return layout.reminderThickness }
        if showsReadyNotice { return layout.reminderThickness }
        if isFailed { return layout.failedThickness }
        // The polished line is the one band that breathes: it takes a row per
        // wrapped line, up to the three-line window.
        let model = transcriptModel
        if !model.isEmpty { return layout.transcriptThickness(lines: model.visibleLineCount) }
        return layout.bottomThickness // lone orb + delivered beat both slim
    }

    /// Whether the surface draws **in** the menu-bar row instead of in a band
    /// hanging below the notch.
    ///
    /// This is the status line's resting form: while there is nothing to read, the
    /// state word and the orb sit in the menu bar itself, on either side of the
    /// camera housing — at the notch's own height, which is what makes it read as
    /// part of the menu bar rather than an overlay laid on top of one. Since the
    /// live transcript is never shown (see `transcriptModel`), this is now the form
    /// a whole dictation is spent in; the notch only opens downward for something a
    /// band is needed for: a banner, a failure reason, a download percentage, the
    /// polished line.
    ///
    /// The wings are wider than half the notch body (190pt vs ~104pt either side),
    /// so the leading label and trailing orb land outside the camera housing
    /// without any special-casing.
    private var isNotchRow: Bool {
        // An agent mid-turn takes the same resting form a dictation does: the
        // caption in one wing, the orb in the other, at menu-bar height. Rendering
        // it as a dropped band put a slab of empty black under the bezel with a
        // caption lost in it — nothing else in the app treats "working" that way.
        if showAgentWorking || showShedWorking { return true }
        // The day on its own is a menu-bar row like every other "nothing to read"
        // state. Dropping a band for one line would put a slab of empty black
        // under the bezel for the ten minutes before a meeting.
        if showAmbientOnly || showCaptureOnly { return true }
        // The notice is a sentence, too long for a wing: it drops a band.
        if showsReadyNotice { return false }
        guard bandIsDictation || isDeliveredBadge else { return false }
        return transcriptModel.isEmpty
    }

    private var rowThickness: CGFloat { layout.rowThickness(for: geometry) }

    private var expandedHeight: CGFloat {
        isNotchRow ? rowThickness : geometry.notchHeight + bandThickness
    }

    /// Whether one of the banners is what the band is carrying. `band` below picks
    /// them in this same order; this is the single "not the dictation indicator"
    /// test the width, thickness and glow all read from.
    private var bandIsBanner: Bool {
        showApproval || showAgentAsk || showDraft || showAgentGlance || showAgentWorking || showAgentReply || showDueReminder || showCommandConfirmation || showDaySummary || showUndelivered
            || showAgentNudge || showLearned || showCleanupReady || showMeeting || showBanner || showReminder
    }

    /// Whether the band is the *transcript-bearing* dictation indicator. Narrower
    /// than "not a banner": a failure and a model download both render through
    /// `DictationStatusView` too, but each has its own width and thickness.
    private var bandIsDictation: Bool {
        !bandIsBanner && !isFailed && state.download == nil
    }

    /// A tap on the command-confirmation band goes where its target says. `.none` never
    /// gets here: the band is not hit-testable then (`allowsHitTesting` below).
    private func tapCommandConfirmation() {
        switch state.commandConfirmationTarget {
        case .notes: onOpenNotes()
        case .microphoneSettings, .soundSettings: onOpenSystemSettings(state.commandConfirmationTarget)
        case .none: break
        }
    }

    /// What the dictation band is doing, as one named state — the value that picks
    /// the orb figure, the state word, **and** the hue the surface is lit in, so
    /// those three can't disagree.
    ///
    /// `.idle` whenever a banner is what's showing: the banners carry their own
    /// meaning and chrome, and lighting the band signal-green behind a Bluetooth
    /// warning would say two different things at once.
    /// Gated on `bandIsBanner`, not `bandIsDictation`: a failure and a download are
    /// dictation states that deserve their light (danger, and a quiet signal), even
    /// though neither carries a transcript.
    private var activity: NotchActivity {
        // The agent bands are the two banners that earn light: a finished reply is
        // a delivery (centre signal bloom, like the checkmark's), and a running
        // turn is machine work (trailing signal, like transcribing). Every other
        // banner stays matte and carries its own colour.
        // The agent bands are matte, like every other banner. The delivered glow
        // was tried behind the reply card and read as a murky gradient smudge
        // under a full card of text — the design system's own warning about a
        // saturated hue at low alpha over pure black. Its character comes from
        // the rails and the type, not haze.
        return bandIsBanner ? .idle : NotchActivity.resolve(from: state)
    }

    /// The Ready notice: the lowest banner rung, drawn by `DictationStatusView`
    /// after the delivered beat. Read from `activity`, so every band above it,
    /// and any live work, already wins.
    private var showsReadyNotice: Bool { activity == .readyNotice }

    /// The words the band is carrying, resolved here rather than in the row so the
    /// band's thickness and the row's line count come from the same wrap — no
    /// measurement round-trip, no one-frame lag between the two.
    ///
    /// **The live transcript is deliberately not shown.** The band reports the
    /// *state* of a dictation, never the words as they stream: reading your own
    /// speech back off the bezel pulls your eyes away from whatever you're
    /// dictating into, and the words are already landing there. So this is empty
    /// for the whole recording → finalizing → polishing stretch — which is what
    /// keeps the surface in its slim menu-bar row form (`isNotchRow`) throughout.
    ///
    /// The one exception is the finished **polished** beat: the rewrite already
    /// happened, so holding the new line for a moment is the only way the
    /// substitution isn't invisible.
    ///
    /// It is resolved at the **expanded** width unconditionally, which looks
    /// circular (the width depends on whether there's a transcript) but isn't:
    /// an empty model means the compact surface, and a non-empty one means the
    /// expanded surface, so the expanded width is the right width whenever the
    /// answer is used at all.
    private var transcriptModel: NotchTranscriptModel {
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

    /// Which of the three widths the current band wants. Dictation is the bar,
    /// sized to the state word it carries, and the delivered beat keeps that bar so its
    /// check lands in the orb's slot, outside the housing; every hint is written against
    /// the banner width.
    ///
    /// The approval card is the one *banner* that takes the bar: it carries three
    /// buttons alongside its two lines, and at banner width the words and the
    /// answers were competing for the same ~200pt.
    private var surfaceKind: NotchSurfaceWidth {
        // The agent panel carries three buttons beside an unbounded command, or a
        // column of model-authored options. Both need the bar, for the same reason
        // the connector approval card does.
        // The reply — collapsed or expanded — takes the bar: "show me the whole
        // thing" at banner width was a skinny tower of over-wrapped text.
        // The draft too: a paragraph at banner width is a tower of short lines.
        if showApproval || showAgentAsk || showDraft || showAgentGlance || showAgentWorking
            || showAgentReply { return .wide }
        // The day is a row in the wings, so it needs the bar's width even though
        // nothing is running — at banner width the title runs under the housing.
        if showAmbientOnly || showShedWorking { return .wide }
        // At rest the mark is one dot in a badge-wide surface.
        if showCaptureOnly { return .glyph }
        guard bandIsDictation, !showsReadyNotice else { return .banner }
        return .wide
    }

    /// The delivered beat: the one dictation state with nothing to read and nothing
    /// running. It stays in the bar's row (`.wide`, no word), and the orb cross-fades to
    /// a check in its own slot. A `.glyph` badge put the check behind the camera housing.
    /// Mirrors `DictationStatusView`'s branch order, which puts the working states first.
    private var isDeliveredBadge: Bool {
        !state.shouldShowLiveTranscript
            && !state.shouldShowPolishedBeat
            && state.preparingEngine == nil
            && state.shouldShowDeliveredBeat
    }

    /// Width of the black surface. The panel itself is always sized for the widest
    /// state, so the surface is framed inside it and centered on the notch.
    ///
    /// The bar's width follows its state word, because the assistant's captions
    /// carry a user-chosen connector name and the leading label lives in the wing:
    /// a caption longer than `wideSideExtension` would otherwise run under the
    /// camera housing rather than widening the band.
    private var surfaceWidth: CGFloat {
        // The expanded reply is the "big notch": it takes the widest surface the
        // panel was sized for, the same cap the assistant's longest captions reach.
        if showAgentReply, state.agents.replyExpanded { return expandedReplyWidth }
        if answerDocument != nil { return expandedAnswerWidth }
        return layout.surfaceWidth(
            for: geometry, surfaceKind, stateLabel: stateLabel, extraWing: extraWing)
    }

    /// The trailing cluster's allowance. Charged only when the state word is
    /// actually riding beside the orb as a chip, which is exactly "there is an
    /// ambient item *and* the app has something of its own to say" — see
    /// `NotchSurfaceLayout.stateChipAllowance`.
    ///
    /// Both operands are cycle-free by construction: neither reads `ambientSlot`,
    /// which is what depends on the wing this feeds.
    private var extraWing: CGFloat {
        !ambientLabel.isEmpty && !ownStateLabel.isEmpty ? layout.stateChipAllowance : 0
    }

    /// The state word the bar is carrying, or "" for every surface that isn't the
    /// bar. Resolved here because it decides the width as well as the content.
    private var stateLabel: String {
        // Both wings can carry text now, and the wings are symmetric — so the band
        // is measured against whichever of the two is wider. See
        // `NotchSurfaceLayout.widerLabel`.
        layout.widerLabel(ownStateLabel, ambientLabel)
    }

    /// The app's *own* state word, with no ambient item folded in.
    ///
    /// Split out from `stateLabel` because `extraWing` has to know whether there is
    /// a chip to make room for, and asking `stateLabel` cannot answer that — it may
    /// be holding the ambient row's text instead. Reading `ambientSlot` from
    /// `extraWing` would have closed a cycle (`extraWing` → `ambientSlot` →
    /// `rowLabelMaxWidth` → `extraWing`), which is a stack overflow at layout time,
    /// not a compile error: the headless renderer died with SIGSEGV on the first
    /// frame that had both an ambient item and a state word.
    private var ownStateLabel: String {
        // The working row's caption carries a file name or a repo name, so like the
        // assistant's connector captions it has to grow the wing rather than
        // truncate against the base width.
        if showAgentWorking, let session = state.agents.openSession {
            // The *sizing* label, not the rendered one: the rendered caption ends in
            // a running clock, and measuring the wing against it re-sized the band
            // every second.
            return NotchAgentWorkingRow.sizingLabel(
                for: session, live: state.agents.log.currentActivity)
        }
        guard surfaceKind == .wide, transcriptModel.isEmpty else { return "" }
        return activity.label(for: state)
    }

    /// The ambient row's text, for **measurement only**.
    ///
    /// Deliberately derived from `nowItem` rather than from `ambientSlot`: the slot
    /// carries `rowLabelMaxWidth`, which is computed from the wing, which is
    /// computed from this string. Reading the slot here would close that loop.
    private var ambientLabel: String {
        // The day on its own keeps the base width, so the bar does not resize with each title.
        // On a notch the title truncates at the leading wing and the moment word rides the
        // trailing wing. With no notch the title runs up to Join. Nothing else is in the row
        // to make room for.
        // The capture mark is measured by its fixed-digit label. It reads `holdsCapture`
        // only, never `ambientSlot` or `rowLabelMaxWidth`: that loop crashes the renderer.
        guard let nowItem, isNotchRow || showAmbientOnly else {
            return holdsCapture ? NotchCaptureMarks.sizingLabel : ""
        }
        if showAmbientOnly { return "" }
        // The dot is the item's prefix, so the item is measured with its room.
        return NotchNowRow.sizingLabel(nowItem, now: now) + (holdsCapture ? " MM" : "")
    }

    /// Ceiling on the leading label in the row form, so a caption past the wing cap
    /// truncates at the housing's edge instead of disappearing behind it.
    private var rowLabelMaxWidth: CGFloat {
        let ceiling = layout.rowLabelMaxWidth(
            for: geometry,
            wing: layout.wideWing(forStateLabel: stateLabel, extra: extraWing))
        // The day on its own is cut at the base wing, with no measured slack in it (see
        // `ambientLabel`), so it keeps a gutter of air off the housing.
        return showAmbientOnly ? ceiling - NotchTranscriptRow.gutter : ceiling
    }

    /// Whether the surface should be dropped down and visible.
    private var isExpanded: Bool {
        // Hints, the delivered beat, and the polish that runs on after a paste
        // all show even when idle. The approval card leads that list because it is
        // the one band with a *caller suspended behind it*: it was only ever on
        // screen because `isPolishing` happened to be holding the band open for the
        // agent loop around it, so anything that raised a card outside that window
        // would have left a write waiting on a question nobody was shown, until it
        // timed out and denied itself.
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
        // The day is not the dictation indicator, so `hidePillWhenIdle` does not
        // govern it — that switch means "do not show me the app at rest", and this
        // has its own (`AppState.nowSurfaceEnabled`). Checked before that guard
        // rather than after, or turning one off would silently disable the other.
        // The capture mark ignores `hidePillWhenIdle` for the same reason: a recording is
        // not the dictation indicator, and hiding it would hide a live mic.
        if showAmbientOnly || showShedWorking || showCaptureOnly { return true }
        guard hasContent else { return false }
        if state.phase == .idle && state.hidePillWhenIdle { return false }
        return true
    }

    /// Whether any state is worth surfacing at all.
    private var hasContent: Bool {
        if showAmbientOnly { return true }
        if state.download != nil || state.preparingEngine != nil { return true }
        if state.shouldShowDeliveredBeat { return true }
        if state.shouldShowLiveTranscript || state.shouldShowPolishedBeat { return true }
        switch state.phase {
        case .recording, .preparingModels, .stopping, .failed: return true
        case .idle: return false
        }
    }

    var body: some View {
        let shape = NotchShape(
            topConcaveRadius: layout.topConcaveRadius,
            bottomCornerRadius: layout.bottomCornerRadius
        )

        let marks = NotchCaptureMarks.marks(for: state, hasNotch: geometry.hasNotch)

        Group {
            if isNotchRow {
                // Drawn *in* the menu-bar row: no dead-zone, because the content
                // lives in the wings either side of the camera housing rather than
                // below it.
                band
                    .frame(maxWidth: .infinity)
                    .frame(height: rowThickness)
            } else {
                VStack(spacing: 0) {
                    // Camera dead-zone — nothing renders behind the physical notch.
                    // Non-hittable so clicks above the band fall through to the
                    // menu bar.
                    Color.clear
                        .frame(height: geometry.notchHeight)
                        .allowsHitTesting(false)

                    band
                        .frame(maxWidth: .infinity)
                        .frame(height: bandThickness)
                }
            }
        }
        .environment(\.notchLeadingWingTaken, leadingWingTaken)
        .frame(width: surfaceWidth, height: isExpanded ? expandedHeight : 0, alignment: .top)
        // The capture marks, over the strip beside the housing. One overlay for every form
        // (the row, the resting surface, the top row of a band), inside the clip below so
        // it stays molded to the notch, and never hittable.
        .overlay(alignment: .top) {
            if marks.leading != nil || marks.trailing != nil {
                NotchCaptureMarks(
                    marks: marks, surfaceWidth: surfaceWidth, surface: surfaceKind,
                    geometry: geometry, layout: layout, level: state.audioLevel,
                    // The Shed row has no slot for the item, so it never sits beside the dot.
                    prefixesItem: ambientSlot != nil && !showShedWorking)
            }
        }
        // Pitch-black fill molded to the physical notch, lit from inside by the
        // current state: ember while it's hearing you, signal while the machine
        // works, danger on a failure. The glow is *inside* the shape (drawn over
        // the fill, under the content) so the clip keeps it molded to the notch —
        // outside it, the light would spill past the band's rounded corners.
        .background {
            shape.fill(Theme.Notch.surface)
                .overlay { NotchGlow(activity: activity) }
                .clipShape(shape)
                // **The fill never takes a click.** The ambient row can be up for
                // the ten minutes before a meeting, and the window has to be
                // interactive for its one control — so without this the black
                // surface would swallow menu-bar clicks either side of the notch
                // for that whole time. Everything in the row is non-hittable too
                // except the Join button and the checkbox, so a click anywhere
                // else falls through exactly as it does today.
                .allowsHitTesting(false)
        }
        .clipShape(shape)
        .opacity(isExpanded ? 1 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Only the interactive banners take clicks (the Bluetooth "use built-in"
        // button, the tappable command confirmation, and the undelivered hint's
        // Copy button); the dictation indicator stays click-through (the panel
        // toggles ignoresMouseEvents to match).
        .allowsHitTesting(showApproval || showAgentAsk || showDraft || showAgentGlance || showAgentReply || showAgentWorking || showAgentNudge || showMeeting || showBanner || (showCommandConfirmation && state.commandConfirmationTarget != .none) || showUndelivered || showDueReminder || answerDocument != nil || ambientHasControl)
        // Appear *instantly* (no animation when expanding), animate only the
        // retract. A spring on the way in read as "the notch appears late" even
        // though the state flips synchronously on key-press. Banners (below) keep
        // the softer spring since they slide in inside an already-open notch.
        .animation(isExpanded ? nil : Theme.Motion.respecting(reduceMotion, Theme.Motion.retract), value: isExpanded)
        // The surface widens when the first words land and narrows when they go —
        // animated so it reads as the notch making room, not as a size jump.
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: surfaceWidth)
        // …and it deepens a row at a time as the transcript wraps onto new lines.
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.quick), value: bandThickness)
        // The notch opening out of the menu-bar row (and closing back into it) is
        // the surface's biggest move, so it gets the settle curve.
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: isNotchRow)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showUndelivered)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showLearned)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showCleanupReady)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showMeeting)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showBanner)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showReminder)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showCommandConfirmation)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showDaySummary)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.quick), value: state.isSpeakingAnswer)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showApproval)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showAgentAsk)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showDraft)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showAgentGlance)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showAgentWorking)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showAgentReply)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showDueReminder)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showAgentNudge)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: state.shouldShowDeliveredBeat)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: state.shouldShowPolishedBeat)
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.appear), value: showsReadyNotice)
    }

    @ViewBuilder
    private var band: some View {
        if showApproval, let approval = state.approvals.pending {
            NotchApprovalBanner(approval: approval) { outcome in
                state.approvals.resolve(outcome)
            }
        } else if showAgentAsk, let ask = state.agents.activeAsk {
            NotchAgentPanel(
                ask: ask,
                sessions: state.agents.sessions,
                askingRepo: state.agents.askingRepo,
                mode: state.agents.askIsFromDesk || state.agents.askIsFromCrew
                    ? nil : (state.agents.askingSession?.mode ?? .ask),
                now: now,
                offersAlways: !state.agents.askIsFromDesk,
                onResolve: { allow, always in
                    state.agents.resolve(ask, allow: allow, always: always)
                },
                onAnswer: { question, selected in
                    guard case .choice(let choice) = ask else { return }
                    state.agents.answer(choice, question: question, selected: selected)
                },
                onSelectMode: { state.agents.setMode($0) },
                onOpenShed: ask.isShedChoice && !state.agents.askIsFromCrew
                    ? { state.agents.shed.openFullSession(ask.requestID) } : nil)
        } else if showDraft, let draft = state.agentDraft {
            NotchDraftBanner(draft: draft, bodyWidth: draftBodyWidth, onAction: onDraft)
        } else if showAgentWorking, let session = state.agents.openSession {
            NotchAgentWorkingRow(
                session: session, now: now,
                orbSize: layout.rowOrbDiameter(for: geometry),
                verticalInset: layout.rowVerticalPadding,
                labelMaxWidth: rowLabelMaxWidth,
                live: state.agents.log.currentActivity,
                onStop: { state.agents.interrupt() },
                ambient: ambientSlot)
        } else if showAgentReply, let reply = state.agents.lastReply {
            // Click for the whole thing; click again for the one-liner. The full
            // reply is stored raw, so the expanded band re-presents it from source
            // rather than expanding the truncated line.
            Group {
                if state.agents.replyExpanded, let document = replyDocument {
                    NotchAgentReplyExpanded(
                        document: document,
                        prompt: state.agents.log.lastUserPrompt,
                        repo: state.agents.openSession?.repo ?? "",
                        duration: state.agents.lastTurnDuration,
                        editedPaths: state.agents.changeSet.editedPaths,
                        tools: state.agents.log.currentTurnTools,
                        surfaceWidth: expandedReplyWidth,
                        kunaiURL: state.agents.openSessionURL,
                        geometry: geometry,
                        onCopy: { state.agents.copyLastReply() })
                } else {
                    NotchAgentReplyBanner(
                        reply: reply,
                        repo: state.agents.openSession?.repo ?? "",
                        duration: state.agents.lastTurnDuration)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { state.agents.toggleReplyExpansion() }
        } else if showAgentGlance {
            NotchAgentGlance(
                sessions: state.agents.sessions,
                selectedID: state.agents.promptTarget?.id,
                now: now,
                onOpen: { state.agents.open(sessionID: $0.id) })
        } else if showDueReminder, let reminder = state.dueReminder {
            NotchDueReminderBanner(
                reminder: reminder,
                isCompleted: state.dueReminderCompleted,
                onToggle: onToggleDueReminder,
                onOpen: onOpenNotes,
                onSnooze: { state.snoozeDueReminder() })
        } else if showCommandConfirmation, let message = state.commandConfirmation {
            NotchCommandConfirmationBanner(
                message: message,
                detail: state.commandConfirmationDetail,
                icon: state.commandConfirmationIcon)
                .contentShape(Rectangle())
                .onTapGesture(perform: tapCommandConfirmation)
        } else if showDaySummary, let summary = state.activeDaySummary {
            if let answerDocument {
                // The provenance takes the slot the coding agent's repo uses.
                NotchAgentReplyExpanded(
                    document: answerDocument,
                    prompt: summary.question,
                    repo: summary.detail,
                    surfaceWidth: expandedAnswerWidth,
                    geometry: geometry,
                    onCopy: onCopyAnswer,
                    accessibilityTitle: "Assistant answer")
            } else {
                NotchDaySummaryBanner(summary: summary, isSpeaking: state.isSpeakingAnswer)
            }
        } else if showAgentNudge, let event = state.agents.nudge {
            NotchAgentNudgeBanner(event: event)
                .contentShape(Rectangle())
                .onTapGesture { state.agents.focus(sessionID: event.sessionID) }
        } else if showUndelivered {
            NotchUndeliveredBanner(
                text: state.undeliveredText ?? "", onCopy: onCopyUndelivered,
                title: state.undeliveredNeedsAccessibility ? "Typing is off" : "Nowhere to type that",
                actionTitle: state.undeliveredNeedsAccessibility ? "Open Settings" : nil,
                action: onOpenAccessibility)
        } else if showLearned, let term = state.learnedTerm {
            NotchLearnedBanner(term: term)
        } else if showCleanupReady {
            NotchCleanupReadyBanner()
        } else if showMeeting {
            if state.meetings.showsPrompt, let call = state.meetings.prompt {
                NotchMeetingPromptBanner(call: call, controller: state.meetings)
            } else {
                NotchMeetingReadyBanner(title: state.meetings.readyNoteTitle ?? "")
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onOpenNotes)
            }
        } else if showBanner {
            NotchBluetoothBanner(state: state)
        } else if showReminder, let line = state.activeReminder {
            NotchReminderBanner(text: line)
        } else if showShedWorking {
            NotchShedWorkingRow(
                harnesses: state.agents.shed.runningHarnesses,
                orbSize: layout.rowOrbDiameter(for: geometry),
                verticalInset: layout.rowVerticalPadding)
        } else if showAmbientOnly, let ambientSlot {
            // The day on its own: no orb, no state word, no chip. On a notch the
            // leading wing holds the marker and the title, and the trailing wing holds
            // the moment word and Join, so the title gets the whole leading wing. With
            // no notch the title is not capped: it runs up to Join, and the moment word
            // follows it. An orb here would claim the app is doing something, and it is
            // not. Everything bunched against one end would read as a slab rather than
            // as the two ends the bar is built around. The bar width does not change.
            HStack(spacing: 0) {
                ambientSlot.row(showsJoin: false, showsMoment: !housingSeparatesWings)
                Spacer(minLength: NotchTranscriptRow.gutter)
                HStack(spacing: 7) {
                    if housingSeparatesWings {
                        ambientSlot.trailingMoment
                    }
                    ambientSlot.trailingJoin
                }
            }
            .padding(.horizontal, NotchTranscriptRow.horizontalPadding)
            .padding(.vertical, layout.rowVerticalPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        } else if showCaptureOnly {
            // Nothing to draw: the mark is the overlay. The view must not be empty, or the
            // modifiers around it (the fill, the frame) draw nothing at all.
            Color.clear
        } else {
            DictationStatusView(
                state: state,
                transcript: transcriptModel,
                activity: activity,
                rowOrbSize: isNotchRow ? layout.rowOrbDiameter(for: geometry) : nil,
                rowVerticalInset: isNotchRow ? layout.rowVerticalPadding : nil,
                rowLabelMaxWidth: isNotchRow ? rowLabelMaxWidth : nil,
                ambient: ambientSlot
            )
        }
    }
}
