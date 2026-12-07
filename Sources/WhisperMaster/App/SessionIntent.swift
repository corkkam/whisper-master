import Foundation

/// What the person asked of a dictation while it was still starting.
///
/// A start is a chain of awaits (microphone permission, the engine, the capture), and
/// the key can be released, double-tapped or pressed again at any point in it. The
/// phase is `.preparingModels` for the whole chain, so none of those events can act on
/// the session directly: `stopRecording` needs a live recording and the engine belongs
/// to the start Task until it ends. They are written here instead, and the Task reads
/// them after each await. Pure, so the hold arithmetic is unit-tested without a Mac.
struct SessionIntent: Equatable {
    /// A hold at least this long meant "dictate", so a start dropped after it is worth a
    /// word on the notch. The same judgement as `HotkeyGesture.tapMaxHold`.
    static let deliberateHold: TimeInterval = 0.35

    /// The key came up (or the session was cancelled) before the recording began.
    private(set) var endRequested = false
    /// A double-tap latched the session before the recording began.
    var handsFreeRequested = false
    /// When the press that opened this start went down, in `systemUptime`.
    let pressedAt: TimeInterval
    /// How long that press had been down when the end was requested. The Task may notice
    /// the end seconds later, behind a slow engine, so the hold is measured here.
    private(set) var heldAtEnd: TimeInterval = 0

    init(pressedAt: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.pressedAt = pressedAt
    }

    /// The first request wins: a second one (a tray Stop after a key release) must not
    /// make a short hold look long.
    mutating func requestEnd(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !endRequested else { return }
        endRequested = true
        heldAtEnd = max(0, now - pressedAt)
    }

    /// True when the dropped press was held long enough that the person expected a
    /// recording. A tap or a slip stays silent.
    var droppedAfterDeliberateHold: Bool {
        endRequested && heldAtEnd >= Self.deliberateHold
    }
}
