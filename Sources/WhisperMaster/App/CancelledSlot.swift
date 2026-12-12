import Foundation

/// The words of a cancelled dictation, in one in-memory slot (`AppState.cancelledSlot`) for 10
/// minutes. The notch band and one tray row read it. It is never written to disk, history, Traces or
/// the clipboard, except when the person clicks Copy or Keep text. The tick empties it at 10 minutes,
/// the next cancel replaces it, and quitting drops it with the process.
struct CancelledSlot: Equatable {
    static let lifetime: TimeInterval = 10 * 60

    let text: String
    let at: Date

    /// The words while the slot lives. The clock is the caller's, so a test injects it.
    func words(at now: Date) -> String? {
        now.timeIntervalSince(at) < Self.lifetime ? text : nil
    }
}
