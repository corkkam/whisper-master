import Foundation

/// The "now" the notch surfaces read.
///
/// The system clock in every shipping path. The headless snapshot renderer
/// (`SnapshotMode`, DEBUG only) pins it for the length of one notch render, so a
/// banner's expiry, a countdown and the time a note was touched are all measured
/// from the same fixed instant and two runs draw the same bytes. Without it a
/// snapshot showed the wall-clock time of the run ("6:14 PM", then "6:15 PM").
///
/// Only the notch's own reads go through it (`AppState`'s banner windows, the
/// pill, the hover band, `NowStore`) and the Crew console's line for a STOP it did not
/// write. A settings page still reads `Date()`, so pin it around a notch render, or
/// around that one Crew render, and nothing else.
enum AppClock {
    /// Written only by `SnapshotMode`. Nil whenever the app itself is running.
    static var pinned: Date?

    static var now: Date { pinned ?? Date() }
}
