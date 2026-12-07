import Foundation

/// What one Crew run did and when, as marks in time, one lane for each agent. The events that the app
/// already reads carry only who did what and when, so a mark holds no path, no text and no note. The Stage
/// draws it (`CrewTraceStrip`), because `crew run --quiet` prints no progress. Pure: no AppKit, no timers.
///
/// A trace is one project's. `events.jsonl` has no run id, so a `run.start` begins a new trace, as it
/// begins a new count in `CrewRunTally`. A terminal run or another session in the same project can add
/// marks too, and the first read of the file is a window of its tail: a run that began before it has no
/// `start`, and the strip says "older not shown".
struct CrewTrace: Equatable, Sendable {
    /// What a mark is. The shape in the strip follows it: a bar, a diamond, a ring, a segment, a cross.
    enum Kind: String, CaseIterable, Sendable {
        case edit, test, huddle, read, blocked
    }

    /// One agent doing one kind of work. A burst of the same work merges into one mark: `at` is its first
    /// event and `to` its last, and `to` equals `at` for a single event.
    struct Mark: Equatable, Sendable {
        var agent: String
        var kind: Kind
        var at: Date
        var to: Date
    }

    /// The most marks one agent keeps, and the most in all. The oldest go first.
    static let perAgentLimit = 80
    static let totalLimit = 400
    /// Events of one agent and kind that are this close (from the end of the last mark) merge. A read or a huddle
    /// round comes in longer bursts.
    static let mergeGap: TimeInterval = 2
    static let slowMergeGap: TimeInterval = 10
    /// The axis is at least this long, and reaches this far past the last mark.
    static let minimumSpan: TimeInterval = 300
    static let roomAfterLast: TimeInterval = 30
    /// The lanes the strip draws: the lead and the busiest agents. The rest are "+N".
    static let laneLimit = 6
    /// The app starts a run a moment before the kit writes its `run.start`, and the clocks differ a little.
    static let startSlack: TimeInterval = 2

    /// The `run.start` of this run. Nil when the first read began after it.
    private(set) var start: Date?
    private(set) var marks: [Mark] = []
    /// The newest event of the project, of any kind. A long test run writes no tool start, but it
    /// writes events, so this does not read as a hang.
    private(set) var lastAt: Date?
    /// A cap dropped the oldest marks.
    private(set) var dropped = false

    init() {}

    init(start: Date?, marks: [Mark], lastAt: Date? = nil, dropped: Bool = false) {
        self.start = start
        self.marks = marks
        self.lastAt = lastAt ?? marks.map(\.to).max()
        self.dropped = dropped
    }

    var isEmpty: Bool { start == nil && marks.isEmpty }

    // MARK: Events

    mutating func apply(_ event: CrewEvent) {
        if event.event == "run.start" {
            self = CrewTrace()
            start = event.ts
        }
        lastAt = max(lastAt ?? event.ts, event.ts)
        guard let kind = Kind(event: event) else { return }
        var agents = [event.agent]
        if kind == .huddle {
            // The leader and each name in `agents`, once each.
            for name in event.agents where !agents.contains(name) { agents.append(name) }
        }
        for agent in agents { add(agent, kind, at: event.ts) }
    }

    private mutating func add(_ agent: String, _ kind: Kind, at time: Date) {
        let gap = kind == .read || kind == .huddle ? Self.slowMergeGap : Self.mergeGap
        // The last mark of this agent and kind, whatever the agent did in between: reads of one agent that
        // alternate with edits still make one read, and the edits stay apart.
        if let index = marks.lastIndex(where: { $0.agent == agent && $0.kind == kind }),
           time.timeIntervalSince(marks[index].to) <= gap {
            marks[index].to = max(marks[index].to, time)
            return
        }
        marks.append(Mark(agent: agent, kind: kind, at: time, to: time))
        if marks.filter({ $0.agent == agent }).count > Self.perAgentLimit,
           let oldest = marks.firstIndex(where: { $0.agent == agent }) {
            marks.remove(at: oldest)
            dropped = true
        }
        if marks.count > Self.totalLimit {
            marks.removeFirst()
            dropped = true
        }
    }

    // MARK: What the strip needs

    /// The time axis: from `start` (else the first mark), at least five minutes, and 30 s past the last
    /// mark, rounded up to a whole minute. Nil when there is nothing to draw.
    struct Axis: Equatable, Sendable {
        var from: Date
        var length: TimeInterval
    }

    var axis: Axis? {
        guard let from = start ?? marks.map(\.at).min() else { return nil }
        let last = marks.map(\.to).max().map { $0.timeIntervalSince(from) + Self.roomAfterLast } ?? 0
        return Axis(from: from, length: max(Self.minimumSpan, (max(last, 0) / 60).rounded(.up) * 60))
    }

    /// The agents that get a lane: the lead first, even with no mark, then each agent with a mark in
    /// this run, by its first mark, so a lane never moves. At most `limit` lanes. `more` counts the agents
    /// that have marks and no lane.
    func lanes(lead: String?, limit: Int = CrewTrace.laneLimit) -> (agents: [String], more: Int) {
        var order: [String] = lead.map { [$0] } ?? []
        for mark in marks where !order.contains(mark.agent) { order.append(mark.agent) }
        let shown = Array(order.prefix(limit))
        return (shown, order.count - shown.count)
    }

    /// A run that this app started shows its own trace only. Until its `run.start` arrives the trace is the
    /// last run's, so it stays hidden: `start` must be at or after the app's start, less a little slack.
    func belongs(toRunStartedAt started: Date) -> Bool {
        start.map { $0 >= started.addingTimeInterval(-Self.startSlack) } ?? false
    }

    /// Nothing before the first mark can be shown, so the strip says so.
    var isCut: Bool { dropped || start == nil }

    /// The strip in words, for VoiceOver: which agent did which kind of work, never a count, because a burst is
    /// one mark. `names` maps an agent id to its name, and an agent that is not in it is read by its id.
    func spoken(lead: String?, names: [String: String]) -> String {
        let (agents, more) = lanes(lead: lead)
        var parts: [String] = []
        for agent in agents {
            let kinds = Kind.allCases.filter { kind in marks.contains { $0.agent == agent && $0.kind == kind } }
            guard !kinds.isEmpty else { continue }
            parts.append((names[agent] ?? agent) + ": " + kinds.map(\.words).joined(separator: ", ") + ".")
        }
        if parts.isEmpty { return "No activity in this run yet." }
        var text = "Activity in this run. " + parts.joined(separator: " ")
        if more > 0 { text += " \(more) more \(more == 1 ? "agent" : "agents") not shown." }
        if isCut { text += " Older activity is not shown." }
        return text
    }
}

extension CrewTrace.Kind {
    /// The plural in a sentence: "edits", "tests", "blocked calls".
    var words: String {
        switch self {
        case .edit: return "edits"
        case .test: return "tests"
        case .huddle: return "huddles"
        case .read: return "reads"
        case .blocked: return "blocked calls"
        }
    }
}
