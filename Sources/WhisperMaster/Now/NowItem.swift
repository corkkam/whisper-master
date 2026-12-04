import Foundation

/// The one thing that has earned the bezel at this second.
///
/// The notch is a single-occupancy surface, so "show me what is relevant right
/// now" cannot be answered with a list — it needs a *total order*, or the surface
/// flickers between two equally plausible candidates as the clock moves. That
/// order is `NowRelevance.pick`, and this is what it returns.
struct NowItem: Equatable, Identifiable, Sendable {
    /// Which rung of the ladder produced this item. Drives the wording, the
    /// colour, and whether a checkbox or a Join button rides beside it.
    enum Kind: Equatable, Sendable {
        /// A meeting that started in the last `NowRelevance.runningWindow` and has not ended.
        case meetingNow
        /// A meeting inside `NowRelevance.meetingHorizon`.
        case meetingSoon
        /// A reminder whose time has passed and which is still not ticked.
        case reminderOverdue
        /// A reminder inside `NowRelevance.reminderHorizon`.
        case reminderSoon
    }

    let id: String
    let kind: Kind
    let title: String
    /// An event's start, or a reminder's due date.
    let at: Date
    /// An event's end. `nil` for a reminder, which is a moment rather than a span.
    let ends: Date?
    /// A conference link found on the event, when there is one. `nil` is the
    /// common case and means the row shows no Join affordance at all — an inert
    /// button that opens nothing is worse than no button.
    let joinURL: URL?
    /// Set for the two reminder rungs, so the row can tick it off in place.
    let reminderID: UUID?
    /// Set for the two event rungs: what a click on Join hides (`NowStore.hideJoined`).
    let eventKey: NowEventKey?

    init(id: String,
         kind: Kind,
         title: String,
         at: Date,
         ends: Date? = nil,
         joinURL: URL? = nil,
         reminderID: UUID? = nil,
         eventKey: NowEventKey? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.at = at
        self.ends = ends
        self.joinURL = joinURL
        self.reminderID = reminderID
        self.eventKey = eventKey
    }

    /// Whether this item is one of the user's own things (a reminder they wrote)
    /// rather than something arriving from a calendar. Ember is reserved for the
    /// former per the design system's §1.
    var isOwn: Bool { reminderID != nil }

    /// Whether the item is past its moment and still unanswered.
    var isLate: Bool { kind == .reminderOverdue }
}

/// One occurrence of an event: its id and its start. A repeating event keeps one id on every
/// day, so the id alone would hide tomorrow's meeting when today's is joined.
struct NowEventKey: Hashable, Sendable {
    let id: String
    let start: Date

    init(_ event: DayEvent) {
        id = event.id
        start = event.start
    }
}

// MARK: - The ladder

/// Picks the single ambient item the notch carries, and builds the ordered day
/// the hover panel unrolls into.
///
/// **Pure and clock-injected.** Every horizon here is a product decision that has
/// to be testable at an arbitrary instant, and every surface that reads it renders
/// on a timer — so nothing in this type may reach for `Date()` on its own.
///
/// **Agents are deliberately absent from this ladder.** A blocked or finished
/// coding agent already has its own surfaces (`NotchAgentAskBanner`,
/// `AgentAttention`, the tray submenu), all of which outrank anything ambient.
/// Adding a sixth rung here would mean two independent systems racing to describe
/// the same session.
enum NowRelevance {
    /// How long before a meeting it starts being worth the bezel.
    static let meetingHorizon: TimeInterval = 10 * 60
    /// The same, for a reminder. Longer than a meeting's, because a reminder is
    /// usually a thing to *do* rather than a room to be in.
    static let reminderHorizon: TimeInterval = 15 * 60
    /// How long a meeting that has started keeps the bezel. After this you are in it or
    /// you have chosen not to be, and "now" is not news.
    static let runningWindow: TimeInterval = 5 * 60
    /// How long an overdue reminder keeps the bezel. A reminder that is hours late is a
    /// backlog item, not an alert, and the hover Today tab still lists it.
    static let overdueWindow: TimeInterval = 60 * 60

    /// The highest-ranked thing inside its horizon, or `nil` for a dark notch.
    ///
    /// All-day events never produce an item. They have no moment to count down to,
    /// so "Company offsite in 6m" would be a lie about a thing that is true for
    /// sixteen hours; they still appear in `timeline`, where the day has room to
    /// say so.
    ///
    /// `hidden` is the events whose Join was clicked: they are out for the rest of the
    /// event. `skipRunning` drops rung 1 while a meeting capture holds the leading wing,
    /// so the wing shows what comes next beside the recording dot.
    static func pick(events: [DayEvent],
                     reminders: [ReminderItem],
                     now: Date,
                     hidden: Set<NowEventKey> = [],
                     skipRunning: Bool = false) -> NowItem? {
        let timed = events.filter { !$0.isAllDay && !hidden.contains(NowEventKey($0)) }
        let live = reminders.filter { !$0.isCompleted && !$0.isDeleted }

        // 1 — a meeting that has just started. The most recently started one wins, so
        // a short stand-up inside a long "focus" block is what gets named.
        if !skipRunning, let running = timed
            .filter({ $0.start <= now && now.timeIntervalSince($0.start) < runningWindow && $0.end > now })
            .max(by: { $0.start < $1.start }) {
            return item(running, kind: .meetingNow)
        }

        // 2 — a meeting about to start.
        if let soon = timed
            .filter({ $0.start > now && $0.start.timeIntervalSince(now) <= meetingHorizon })
            .min(by: { $0.start < $1.start }) {
            return item(soon, kind: .meetingSoon)
        }

        // 3 — a reminder that is late, for the first hour. The window is applied before
        // the oldest is taken, or a reminder from last week would hide one from ten
        // minutes ago. Oldest first inside the window: the one that has been waiting
        // longest is the one being ignored.
        if let overdue = live
            .filter({ $0.dueDate <= now && now.timeIntervalSince($0.dueDate) <= overdueWindow })
            .min(by: { $0.dueDate < $1.dueDate }) {
            return item(overdue, kind: .reminderOverdue)
        }

        // 4 — a reminder about to come due.
        if let dueSoon = live
            .filter({ $0.dueDate > now && $0.dueDate.timeIntervalSince(now) <= reminderHorizon })
            .min(by: { $0.dueDate < $1.dueDate }) {
            return item(dueSoon, kind: .reminderSoon)
        }

        return nil
    }

    private static func item(_ event: DayEvent, kind: NowItem.Kind) -> NowItem {
        NowItem(
            id: "event:\(event.id)",
            kind: kind,
            title: event.title,
            at: event.start,
            ends: event.end,
            joinURL: event.joinURL,
            eventKey: NowEventKey(event))
    }

    private static func item(_ reminder: ReminderItem, kind: NowItem.Kind) -> NowItem {
        NowItem(
            id: "reminder:\(reminder.id.uuidString)",
            kind: kind,
            title: reminder.displayTitle,
            at: reminder.dueDate,
            reminderID: reminder.id)
    }
}

// MARK: - Wording

/// How an item's moment is said on the bezel.
///
/// **Coarse on purpose.** The band's one rule about motion is that nothing pulses,
/// and a countdown redrawing every second is that rule broken by another route —
/// so the smallest unit here is the minute, and a surface reading this only has to
/// repaint when the minute turns.
enum NowPhrase {
    /// "now", "in 6m", "overdue" or "in 2h".
    static func moment(for item: NowItem, now: Date) -> String {
        switch item.kind {
        case .meetingNow:
            return "now"
        case .reminderOverdue:
            return "overdue"
        case .meetingSoon, .reminderSoon:
            return "in " + relative(item.at.timeIntervalSince(now))
        }
    }

    /// A whole-minute distance, rounded **up** so a meeting 30 seconds away reads
    /// "in 1m" rather than "in 0m". Hours past 90 minutes, because "in 118m" is a
    /// number nobody converts.
    static func relative(_ interval: TimeInterval) -> String {
        let minutes = max(1, Int((interval / 60).rounded(.up)))
        guard minutes > 90 else { return "\(minutes)m" }
        let hours = Int((Double(minutes) / 60).rounded())
        return "\(hours)h"
    }

    static let clock: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        return f
    }()
}
