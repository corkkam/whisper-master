import CoreGraphics

/// The Esc rule of the one key tap (`FnKeyTap`). The tap keeps one of these behind a lock and asks
/// it about each Esc key event. Pure: no clock, no keyboard, no tap.
///
/// One tap may consume Esc only while the push-to-talk key is down and `phase == .recording`. The
/// main actor sets `armed` (`EscapeCancel.armed`). The callback also needs the key's bit in the
/// event's own flags, so a flag that lags a key release by a tick consumes nothing.
struct EscapeCancel: Equatable {
    /// Esc. The tap reads the key code, never the characters.
    static let keyCode: UInt16 = 53

    enum Action: Equatable {
        /// Not ours: the front app gets the event.
        case pass
        /// The Esc key-down that cancels. The tap consumes it and cancels the capture.
        case cancel
        /// An auto-repeat or the key-up of the press that cancelled. The tap consumes it.
        case consume
    }

    /// Set by the main actor: a hold-to-talk recording is live, the key is down and no latch holds.
    var armed = false
    /// The push-to-talk key's bit (`HotkeyOption.modifierBit`). Zero consumes nothing.
    var modifierBit: UInt = 0
    /// The Esc press that cancelled is still down. Written only by `decide`, on the tap thread.
    var pressIsDown = false

    /// The main actor's half of the rule. `keyDown` is the push-to-talk key's physical state.
    static func armed(phase: RecordingPhase, keyDown: Bool, handsFree: Bool, holdToTalk: Bool) -> Bool {
        phase == .recording && keyDown && !handsFree && holdToTalk
    }

    mutating func decide(type: CGEventType, keyCode: UInt16, flags: UInt, isRepeat: Bool) -> Action {
        guard keyCode == Self.keyCode else { return .pass }
        switch type {
        case .keyDown:
            if isRepeat { return pressIsDown ? .consume : .pass }
            guard armed, modifierBit != 0, flags & modifierBit != 0 else {
                // A new press that passes ends the old one, so a lost key-up eats nothing later.
                pressIsDown = false
                return .pass
            }
            // One press cancels once, even before the main actor has seen the phase change.
            armed = false
            pressIsDown = true
            return .cancel
        case .keyUp:
            defer { pressIsDown = false }
            return pressIsDown ? .consume : .pass
        default:
            return .pass
        }
    }
}
