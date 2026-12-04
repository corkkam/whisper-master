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

    /// A `run.start` begins a new run, so the count starts again.
    mutating func apply(_ event: CrewEvent) {
        switch event.event {
        case "run.start":
            self = CrewRunTally()
        case "tool.start":
            switch event.kind {
            case "edit": edits += 1
            case "test", "build": tests += 1
            default: break
            }
        case "huddle.start":
            huddles += 1
        case "guard.deny":
            blocked += 1
        default:
            break
        }
    }
}
