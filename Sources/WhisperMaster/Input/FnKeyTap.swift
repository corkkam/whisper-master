import AppKit
import CoreGraphics
import OSLog
import os

/// What the Globe-key tap is doing, for Recording settings. Transient (never
/// persisted), written only by the view model.
enum FnKeyTapStatus: Equatable {
    /// fn is neither the push-to-talk key nor the effective coding-agent key, so
    /// no tap exists and macOS keeps its own Globe action.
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
/// switch, Apple dictation), and feeds the same events to our hotkey code.
///
/// An active (`.defaultTap`) session tap at the head of the chain, on `flagsChanged`
/// only, on its own thread and run loop. The callback returns nil for fn events (key
/// code 63) while fn is a key we own, and passes every other event unchanged, so
/// fn+F-keys and fn+arrows are not touched by it (not verified on hardware yet).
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
    private let onFlags: Handler
    private let onResumed: @MainActor () -> Void
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    /// Touched on the tap thread only.
    private var disabledCount = 0

    private init(onFlags: @escaping Handler, onResumed: @escaping @MainActor () -> Void) {
        self.onFlags = onFlags
        self.onResumed = onResumed
    }

    /// Creates the tap and starts its thread. Nil when macOS refuses it (no
    /// Accessibility grant, or a stale one). `onResumed` runs on the main queue after
    /// the tap re-enabled itself, because an fn release may have been missed.
    @MainActor
    static func start(onFlags: @escaping Handler, onResumed: @escaping @MainActor () -> Void) -> FnKeyTap? {
        let tap = FnKeyTap(onFlags: onFlags, onResumed: onResumed)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(1) << CGEventType.flagsChanged.rawValue,
            callback: fnTapCallback,
            userInfo: Unmanaged.passUnretained(tap).toOpaque()),
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        else { return nil }
        tap.port = port
        tap.source = source
        tap.owned.withLock { $0 = true }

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
