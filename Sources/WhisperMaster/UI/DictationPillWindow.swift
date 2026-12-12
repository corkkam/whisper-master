import AppKit
import SwiftUI

/// Owns the borderless, click-through panel that hosts the notch dictation
/// surface, keeping it anchored to the notch as displays change.
@MainActor
final class DictationPillWindow {
    private let panel: NSPanel
    private let host: NSHostingView<DictationPillContent>
    private let state: AppState
    private let layout = NotchSurfaceLayout()
    /// Opens Settings → Notes & Reminders when the command-confirmation banner is
    /// tapped. Injected by `AppDelegate`, which owns the settings window.
    private let onOpenNotes: () -> Void
    /// Opens the Microphone or Sound pane when the confirmation band's target says so.
    private let onOpenSystemSettings: (NotchTapTarget) -> Void
    /// Opens the Accessibility pane from the undelivered banner's **Open Settings**.
    private let onOpenAccessibility: () -> Void
    /// Copies the undelivered transcript when its banner's Copy button is tapped.
    /// Injected by `AppDelegate`, which owns the view model that does the copying.
    private let onCopyUndelivered: () -> Void
    /// Copies a long assistant answer from its expanded band.
    private let onCopyAnswer: () -> Void
    /// The draft band's buttons. Injected by `AppDelegate`, whose view model types.
    private let onDraft: (NotchDraftBanner.Action) -> Void
    /// Ticks the due-reminder banner's checkbox on or off. Injected by
    /// `AppDelegate`, which holds the pre-tick snapshot an un-tick restores.
    private let onToggleDueReminder: () -> Void
    private let onCompleteNowReminder: (UUID) -> Void
    private let onJoin: (URL) -> Void
    /// The x on the live bar, and Keep text on the Cancelled band. Injected by `AppDelegate`.
    private let onCancelCapture: () -> Void
    private let onKeepCancelled: () -> Void

    private var screenObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var followTimer: Timer?
    /// Last screen the panel was placed on, so a 0.25s tick that finds the
    /// pointer still there is a no-op (a frame write every tick is a permanent
    /// background cost).
    private var appliedScreenNumber: NSNumber?
    /// The meeting dot's target in the host view's top-left coordinates, while it is drawn.
    private var meetingDotFrame: CGRect?
    /// Samples the pointer against `meetingDotFrame` while the dot is drawn. Polled like the hover band:
    /// a global mouse monitor stops seeing moves once this window takes clicks.
    private var dotTimer: Timer?
    private static let dotSampleInterval: TimeInterval = 0.06

    init(
        state: AppState,
        onOpenNotes: @escaping () -> Void = {},
        onOpenSystemSettings: @escaping (NotchTapTarget) -> Void = { _ in },
        onOpenAccessibility: @escaping () -> Void = {},
        onCopyUndelivered: @escaping () -> Void = {},
        onCopyAnswer: @escaping () -> Void = {},
        onDraft: @escaping (NotchDraftBanner.Action) -> Void = { _ in },
        onToggleDueReminder: @escaping () -> Void = {},
        onCompleteNowReminder: @escaping (UUID) -> Void = { _ in },
        onJoin: @escaping (URL) -> Void = { _ in },
        onCancelCapture: @escaping () -> Void = {},
        onKeepCancelled: @escaping () -> Void = {}
    ) {
        self.state = state
        self.onOpenNotes = onOpenNotes
        self.onOpenSystemSettings = onOpenSystemSettings
        self.onOpenAccessibility = onOpenAccessibility
        self.onCopyUndelivered = onCopyUndelivered
        self.onCopyAnswer = onCopyAnswer
        self.onDraft = onDraft
        self.onToggleDueReminder = onToggleDueReminder
        self.onCompleteNowReminder = onCompleteNowReminder
        self.onJoin = onJoin
        self.onCancelCapture = onCancelCapture
        self.onKeepCancelled = onKeepCancelled

        panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The pill draws on the physical black bezel, so it stays ink whatever
        // the app-wide light/dark setting is — a light band on a notch reads as
        // broken. Pinning the panel also keeps `Theme.Notch` resolving on-dark.
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.hasShadow = false
        panel.isMovable = false
        panel.ignoresMouseEvents = true

        host = NSHostingView(rootView: DictationPillContent(
            state: state,
            onOpenNotes: onOpenNotes,
            onOpenSystemSettings: onOpenSystemSettings,
            onOpenAccessibility: onOpenAccessibility,
            onCopyUndelivered: onCopyUndelivered,
            onCopyAnswer: onCopyAnswer,
            onDraft: onDraft,
            onToggleDueReminder: onToggleDueReminder,
            onCompleteNowReminder: onCompleteNowReminder,
            onJoin: onJoin,
            onCancelCapture: onCancelCapture,
            onKeepCancelled: onKeepCancelled))
        host.autoresizingMask = [.width, .height]
        panel.contentView = host

        observeEnvironment()
        startFollowing()
        reposition()
        followClicks()
    }

    func show() {
        panel.orderFrontRegardless()
        startFollowing()
    }

    func hide() {
        panel.orderOut(nil)
    }

    /// Let the panel receive clicks only while it shows an interactive element
    /// (the Bluetooth-mic banner, the tappable command confirmation, a due
    /// reminder's checkbox, the undelivered hint's Copy button). Otherwise it
    /// stays click-through so the
    /// passive dictation indicator never intercepts the menu bar.
    func setInteractive(_ interactive: Bool) {
        // Driven from the 0.5s refresh loop, so only write on a real change — a
        // window property assignment is a round-trip to the window server, and the
        // answer is the same on nearly every tick.
        guard panel.ignoresMouseEvents == interactive else { return }
        panel.ignoresMouseEvents = !interactive
    }

    /// Whether the panel takes a click now. Tests read it.
    var takesClicks: Bool { !panel.ignoresMouseEvents }

    /// Clicks follow the band in the step that changes it, so a click on a card that just dropped
    /// lands, and a menu-bar click just after a band retracts reaches the menu. Observation fires
    /// before the write, so the read waits for the next main-actor turn, the one SwiftUI draws the
    /// band in. The 0.5 s tick in `AppDelegate` stays the backstop for a band that ends on a clock,
    /// which no write announces.
    private func followClicks() {
        let takesClicks = withObservationTracking {
            state.notchWindowTakesClicks
        } onChange: { [weak self] in
            Task { @MainActor in self?.followClicks() }
        }
        setInteractive(takesClicks)
    }

    /// The display the pointer is on, so a multi-monitor setup shows the band
    /// on the screen being used. A notchless external still gets the band at
    /// top-center (`NotchGeometry.measure` already handles a missing notch).
    private var targetScreen: NSScreen? {
        PointerScreen.current()
    }

    private func startFollowing() {
        guard followTimer == nil else { return }
        let timer = Timer(timeInterval: PointerScreen.followInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.followPointerScreen() }
        }
        RunLoop.main.add(timer, forMode: .common)
        followTimer = timer
    }

    private func followPointerScreen() {
        guard let screen = targetScreen else { return }
        guard PointerScreen.number(of: screen) != appliedScreenNumber else { return }
        reposition()
    }

    private func reposition() {
        guard let screen = targetScreen else { return }
        appliedScreenNumber = PointerScreen.number(of: screen)

        let geometry = NotchGeometry.measure(screen)
        let size = layout.panelSize(for: geometry)
        let origin = layout.panelOrigin(for: geometry, on: screen)

        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        host.rootView = DictationPillContent(
            state: state,
            geometry: geometry,
            layout: layout,
            onOpenNotes: onOpenNotes,
            onOpenSystemSettings: onOpenSystemSettings,
            onOpenAccessibility: onOpenAccessibility,
            onCopyUndelivered: onCopyUndelivered,
            onCopyAnswer: onCopyAnswer,
            onDraft: onDraft,
            onToggleDueReminder: onToggleDueReminder,
            onCompleteNowReminder: onCompleteNowReminder,
            onJoin: onJoin,
            onCancelCapture: onCancelCapture,
            onKeepCancelled: onKeepCancelled,
            onMeetingDotFrame: { [weak self] in self?.meetingDotFrameChanged($0) })
    }

    // MARK: - The meeting dot

    private func meetingDotFrameChanged(_ frame: CGRect?) {
        meetingDotFrame = frame
        if frame == nil {
            dotTimer?.invalidate()
            dotTimer = nil
        } else if dotTimer == nil {
            let timer = Timer(timeInterval: Self.dotSampleInterval, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.samplePointerOnDot() }
            }
            RunLoop.main.add(timer, forMode: .common)
            dotTimer = timer
        }
        samplePointerOnDot()
    }

    private func samplePointerOnDot() {
        guard let frame = meetingDotFrame, panel.isVisible else {
            state.setPointerOnMeetingDot(false)
            return
        }
        let point = panel.convertPoint(fromScreen: NSEvent.mouseLocation)
        state.setPointerOnMeetingDot(frame.contains(CGPoint(x: point.x, y: host.bounds.height - point.y)))
    }

    private func observeEnvironment() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reposition()
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reposition()
            }
        }
    }

    deinit {
        followTimer?.invalidate()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }
}
