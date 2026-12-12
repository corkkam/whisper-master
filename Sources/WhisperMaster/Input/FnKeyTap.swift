import AppKit
import CoreGraphics
import OSLog
import os

/// What the Globe-key tap is doing, for Recording settings. Transient (never
/// persisted), written only by the view model.
enum FnKeyTapStatus: Equatable {
    /// fn is neither the push-to-talk key nor the effective coding-agent key, so
    /// no tap holds it and macOS keeps its own Globe action. (A tap may still run for Esc.)
    case notNeeded
    /// The tap exists and macOS reports it enabled. Not verified on hardware yet:
    /// "enabled" says the tap runs, not that the emoji picker stays closed.
    case live
    /// fn is a hotkey but Accessibility is off, so no tap can be made. The NSEvent
    /// monitors still dictate, and macOS also acts on the Globe key.
    case needsAccessibility
    /// Accessibility is on but macOS refused the tap, or an NSEvent monitor still
    /// saw an fn event while the tap was live (the tap is not in front).
    case failed
}

/// Swallows the Globe/**fn** key before macOS acts on it (emoji picker, input-source
/// switch, Apple dictation), and feeds the same events to our hotkey code. It is also the
/// one tap that consumes Esc, only while `EscapeCancel` says so.
///
/// An active (`.defaultTap`) session tap at the head of the chain, on `flagsChanged`,
/// `keyDown` and `keyUp`, on its own thread and run loop. The callback returns nil for fn
/// events (key code 63) while fn is a key we own, and for the Esc events `EscapeCancel`
/// takes. It passes every other event unchanged, so fn+F-keys and fn+arrows are not touched
/// by it (not verified on hardware yet). Every key on the Mac passes through the callback,
/// so a key other than Esc leaves it before any lock.
/// Swallowed events never reach the NSEvent monitors (expected, not verified on
/// hardware yet), so the callback hands each one to `HotkeyManager` and
/// `ModifierChordMonitor` itself, on the main queue and in order.
///
/// Needs Accessibility only. The caller (`AppDelegate.reconcileFnKeyTap`) never
/// creates it while `AXIsProcessTrusted()` is false, and removes it when fn stops
/// being a hotkey. It writes no system setting.
///
/// **Limit:** when two apps hold head-insert taps, the one that started last sees fn
/// first and the other hears nothing (Wispr Flow, Karabiner). Not detectable here.
///
/// `@unchecked Sendable`: the mutable state is set before the thread starts, or is
/// touched only on the tap thread, or sits behind `owned`'s lock.
final class FnKeyTap: @unchecked Sendable {
    /// Key code, flags raw value, system uptime, and the raw event timestamp (nil
    /// for a synthesized release). The stamp is for ordering only, never a clock.
    typealias Handler = @MainActor (_ keyCode: UInt16, _ flags: UInt, _ now: TimeInterval, _ stamp: UInt64?) -> Void

    /// NX_SECONDARYFNMASK: set on the fn key's own events while it is down.
    static let fnMask = UInt(CGEventFlags.maskSecondaryFn.rawValue)

    /// What the one tap listens to: modifier changes (fn) and the key events of the Esc rule.
    static let eventMask: CGEventMask =
        (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
        | (CGEventMask(1) << CGEventType.keyDown.rawValue)
        | (CGEventMask(1) << CGEventType.keyUp.rawValue)

    /// The whole swallow decision. True only for a `flagsChanged` event of the fn key
    /// while fn is the push-to-talk key or the effective coding-agent key.
    static func shouldSwallow(type: CGEventType, keyCode: UInt16, fnIsOwned: Bool) -> Bool {
        fnIsOwned && type == .flagsChanged && keyCode == HotkeyManager.HotkeyOption.fn.keyCode
    }

    /// Dev builds log the tap's health and count pickers that opened anyway.
    static var devChecksOn: Bool { ReleaseChannel.current == .dev }

    /// System uptime when the tap went live. An fn event an NSEvent monitor saw
    /// before this is not evidence that the tap leaks.
    private(set) var startedAt: TimeInterval = 0

    private let owned = OSAllocatedUnfairLock(initialState: false)
    /// The Esc rule. The main actor writes `armed` and the key's bit (`setEscapeCancel`); the tap
    /// thread runs `decide` and owns the rest.
    private let escape = OSAllocatedUnfairLock(initialState: EscapeCancel())
    private let onFlags: Handler
    private let onResumed: @MainActor () -> Void
    private let onEscape: @MainActor () -> Void
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    /// Touched on the tap thread only.
    private var disabledCount = 0

    private init(
        onFlags: @escaping Handler, onResumed: @escaping @MainActor () -> Void,
        onEscape: @escaping @MainActor () -> Void
    ) {
        self.onFlags = onFlags
        self.onResumed = onResumed
        self.onEscape = onEscape
    }

    /// Creates the tap and starts its thread. Nil when macOS refuses it (no
    /// Accessibility grant, or a stale one). `ownsFn` is whether fn is a key we own: the tap
    /// exists for Esc whichever key is push-to-talk. `onResumed` runs on the main queue after
    /// the tap re-enabled itself, because an fn release may have been missed. `onEscape` runs
    /// on the main queue for the Esc key-down that `EscapeCancel` took.
    @MainActor
    static func start(
        ownsFn: Bool, onFlags: @escaping Handler, onResumed: @escaping @MainActor () -> Void,
        onEscape: @escaping @MainActor () -> Void
    ) -> FnKeyTap? {
        let tap = FnKeyTap(onFlags: onFlags, onResumed: onResumed, onEscape: onEscape)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: fnTapCallback,
            userInfo: Unmanaged.passUnretained(tap).toOpaque()),
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        else { return nil }
        tap.port = port
        tap.source = source
        tap.owned.withLock { $0 = ownsFn }

        // The thread's closure holds `tap` until the run loop ends, so no callback
        // can run on a freed object.
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            let loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(loop, source, .commonModes)
            tap.runLoop = loop
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "FnKeyTap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()

        CGEvent.tapEnable(tap: port, enable: true)
        guard CGEvent.tapIsEnabled(tap: port) else {
            tap.stop()
            return nil
        }
        tap.startedAt = ProcessInfo.processInfo.systemUptime
        if devChecksOn { logTapList() }
        return tap
    }

    /// The main actor's input to the Esc rule. It leaves `pressIsDown` to the tap thread.
    func setEscapeCancel(armed: Bool, modifierBit: UInt) {
        escape.withLock {
            $0.armed = armed
            $0.modifierBit = modifierBit
        }
    }

    /// Fn stops being swallowed at once, then the tap comes down: disable, invalidate
    /// the port, remove the source, stop the run loop.
    func stop() {
        owned.withLock { $0 = false }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let runLoop, let source {
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            CFRunLoopStop(runLoop)
        }
    }

    /// Runs on the tap thread. Keep it constant-time: a stall here delays Shift and
    /// Command system-wide until macOS disables the tap.
    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            disabledCount += 1
            // A key-up may have gone by while the tap was off.
            escape.withLock { $0.pressIsDown = false }
            if Self.devChecksOn {
                Log.app.notice("fn tap disabled (\(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public)), count \(self.disabledCount)")
            }
            // Only while trusted: with the grant revoked the tap must stay off, and
            // the 0.5 s reconcile removes it.
            if AXIsProcessTrusted(), let port { CGEvent.tapEnable(tap: port, enable: true) }
            DispatchQueue.main.async { [onResumed] in MainActor.assumeIsolated { onResumed() } }
            return Unmanaged.passUnretained(event)
        }
        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyDown || type == .keyUp { return handleKey(type, keyCode, event) }
        guard Self.shouldSwallow(type: type, keyCode: keyCode, fnIsOwned: owned.withLock { $0 }) else {
            return Unmanaged.passUnretained(event)
        }
        let flags = UInt(truncatingIfNeeded: event.flags.rawValue)
        let now = ProcessInfo.processInfo.systemUptime
        let stamp = event.timestamp
        // `DispatchQueue.main.async` keeps order; `Task { @MainActor }` does not.
        DispatchQueue.main.async { [onFlags] in
            MainActor.assumeIsolated {
                onFlags(keyCode, flags, now, stamp)
                if Self.devChecksOn, flags & Self.fnMask == 0 { Self.watchForPicker() }
            }
        }
        return nil
    }

    /// A key event. Only Esc is ever ours: every other key leaves before the lock.
    private func handleKey(_ type: CGEventType, _ keyCode: UInt16, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard keyCode == EscapeCancel.keyCode else { return Unmanaged.passUnretained(event) }
        let flags = UInt(truncatingIfNeeded: event.flags.rawValue)
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        switch escape.withLock({ $0.decide(type: type, keyCode: keyCode, flags: flags, isRepeat: isRepeat) }) {
        case .pass:
            return Unmanaged.passUnretained(event)
        case .consume:
            return nil
        case .cancel:
            DispatchQueue.main.async { [onEscape] in MainActor.assumeIsolated { onEscape() } }
            return nil
        }
    }

    // MARK: - Dev builds: did the picker open anyway?

    @MainActor private static var leakedCount = 0

    /// After a swallowed fn release, look for an on-screen emoji picker at 0.3 s and
    /// 1 s. A hit is a leak: log `fn_picker_leaked` and count it (once per release).
    @MainActor
    private static func watchForPicker() {
        var found = false
        for delay in [0.3, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated {
                    guard !found, pickerIsOnScreen() else { return }
                    found = true
                    leakedCount += 1
                    Log.app.notice("fn_picker_leaked count \(leakedCount)")
                }
            }
        }
    }

    private static func pickerIsOnScreen() -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { window in
            let owner = window[kCGWindowOwnerName as String] as? String ?? ""
            let title = window[kCGWindowName as String] as? String ?? ""
            return owner.contains("CharacterPalette") || owner.contains("Emoji") || title.contains("Emoji")
        }
    }

    /// One line per event tap on this Mac, once, so a second app's tap in front of
    /// ours shows in the log.
    private static func logTapList() {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return }
        var taps = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
        guard CGGetEventTapList(count, &taps, &count) == .success else { return }
        for tap in taps.prefix(Int(count)) {
            Log.app.notice("fn tap list: pid \(tap.tappingProcess) point \(tap.tapPoint.rawValue) options \(tap.options.rawValue) mask \(String(tap.eventsOfInterest, radix: 16)) enabled \(tap.enabled)")
        }
    }
}

private let fnTapCallback: CGEventTapCallBack = { _, type, event, info in
    guard let info else { return Unmanaged.passUnretained(event) }
    return Unmanaged<FnKeyTap>.fromOpaque(info).takeUnretainedValue().handle(type, event)
}
