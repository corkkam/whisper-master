import Foundation

/// Names a microphone that delivers only silence, while the person is speaking into it.
///
/// A device that is muted, unplugged-but-listed or on the wrong input hands the capture
/// graph buffers of exact zeros, and the old notch said "Dictating" over a dead line.
/// This reads **only the level the capture service already measures** for the orb (RMS,
/// now the loudest channel). It never sees a sample, keeps nothing, sets no device and
/// reads no words, so it cannot tell a quiet room from a muted mic: a threshold this low
/// (`silentLevel`) means digital silence, which is what a muted input sends.
///
/// Pure, so the arithmetic is unit-tested without a Mac (`SilenceWatchTests`).
struct SilenceWatch: Equatable {
    /// At or below this a buffer is silent. About -100 dBFS: a live microphone's own
    /// noise floor sits far above it, and a muted one sends exact zeros.
    static let silentLevel: Float = 0.00001
    /// How long measured silence runs, from the first measured buffer, before it fires.
    static let fireAfter: TimeInterval = 2.0
    /// A session shorter than this that ends with no words says nothing: it was a tap.
    static let heardNothingMinSession: TimeInterval = 1.5
    /// The longest device name the notch row and band carry.
    static let nameLimit = 18

    /// When the first measured buffer arrived (`systemUptime`).
    private var firstMeasuredAt: TimeInterval?
    /// The first buffer with sound ends the watch for the rest of the session.
    private(set) var heardSound = false
    /// True from the moment the watch fires until a buffer with sound arrives.
    private(set) var isFiring = false

    /// Feed one buffer's level, before any smoothing. `nil` is a buffer the service did
    /// not measure (no float data, or no frames), which is neither silence nor sound.
    /// - Returns: true when `isFiring` changed, so the caller reads the device name and
    ///   touches the notch only then, not once per buffer.
    @discardableResult
    mutating func observe(level: Float?, at now: TimeInterval) -> Bool {
        guard let level, !heardSound else { return false }
        if level > Self.silentLevel {
            heardSound = true
            let wasFiring = isFiring
            isFiring = false
            return wasFiring
        }
        let start = firstMeasuredAt ?? now
        firstMeasuredAt = start
        guard !isFiring, now - start >= Self.fireAfter else { return false }
        isFiring = true
        return true
    }

    /// What a session that ended with no words should say.
    enum EmptyEnd: Equatable {
        /// The watch is still firing: the microphone sent nothing for the whole hold.
        case noSound
        /// The microphone had sound and the engine heard no words, after a real hold.
        case heardNothing
        /// Too short, or never measured: say nothing, as before.
        case nothing
    }

    func emptyEnd(sessionDuration: TimeInterval) -> EmptyEnd {
        if isFiring { return .noSound }
        if heardSound, sessionDuration > Self.heardNothingMinSession { return .heardNothing }
        return .nothing
    }

    /// "No sound from MacBook Pro Micr\u{2026}". A name longer than `nameLimit` is cut
    /// to it, ellipsis included. A device that has no readable name (`AudioInputDevices`
    /// answers "unknown") is "the microphone", not a literal "unknown".
    static func headline(forInputNamed name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "unknown" else { return "No sound from the microphone" }
        let shown = trimmed.count > nameLimit
            ? String(trimmed.prefix(nameLimit - 1)).trimmingCharacters(in: .whitespaces) + "\u{2026}"
            : trimmed
        return "No sound from \(shown)"
    }
}
