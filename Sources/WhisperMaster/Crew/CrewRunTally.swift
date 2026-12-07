import Foundation

/// What a run has done so far, counted from the events of its project. `crew run --quiet`
/// prints no progress, and the Stage shows this in its place. Pure: no AppKit, no timers.
struct CrewRunTally: Equatable, Sendable {
    var edits = 0
    /// Test runs and builds.
    var tests = 0
    var huddles = 0
    /// The guard denied a tool call.
    var blocked = 0

    /// A `run.start` begins a new run, so the count starts again. The kind of each event is
    /// `CrewTrace.Kind(event:)`, the same map the strip uses, so a counter and its marks agree.
    mutating func apply(_ event: CrewEvent) {
        if event.event == "run.start" {
            self = CrewRunTally()
            return
        }
        switch CrewTrace.Kind(event: event) {
        case .edit?: edits += 1
        case .test?: tests += 1
        // A huddle counts once, at its start. Its later rounds add marks and no count.
        case .huddle? where event.event == "huddle.start": huddles += 1
        case .blocked?: blocked += 1
        default: break
        }
    }
}

extension CrewTrace.Kind {
    /// The one map from an event to a kind of work, for the counters and for the marks. A tool start by its
    /// kind (a build counts as a test, a search as a read), a huddle start or round, and a tool call that
    /// the guard denied. Nil for every other event.
    init?(event: CrewEvent) {
        switch event.event {
        case "tool.start":
            switch event.kind {
            case "edit": self = .edit
            case "test", "build": self = .test
            case "read", "search": self = .read
            default: return nil
            }
        case "huddle.start", "huddle.round": self = .huddle
        case "guard.deny": self = .blocked
        default: return nil
        }
    }
}
