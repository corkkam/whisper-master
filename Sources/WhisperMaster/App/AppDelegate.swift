import AppKit
import ClerkKit
import Sparkle
import SwiftUI
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var window: NSWindow?
    /// What the tray currently shows, so the same 0.5s loop only rebuilds the icon /
    /// rewrites the tooltip and menu header when the state behind them changed. The
    /// icon is keyed by SF Symbol name, with `""` standing for the brand logo.
    private var appliedTrayIconKey: String?
    private var appliedTrayTooltip: String?
    private var appliedTrayHeader: String?
    private var hotkeyManager: HotkeyManager?
    /// Watches the fn + control chord — "what I'm about to say goes to the
    /// assistant, not the cursor" (see `setupHotkey`).
    private var commandChordMonitor: ModifierChordMonitor?
    /// Watches the user-chosen key that talks to a coding agent. Nil whenever no key
    /// is chosen, or the chosen one collides with push-to-talk — a monitor for a key
    /// we would refuse to act on is a monitor that should not exist.
    private var agentHotkeyManager: HotkeyManager?
    /// The one key tap (`reconcileFnKeyTap`): it swallows the Globe key while it is a hotkey and
    /// consumes Esc for a cancel (`EscapeCancel`). Nil when Accessibility is off or macOS refused it.
    private var fnKeyTap: FnKeyTap?
    /// `(wantsFn, trusted)` the tap was last reconciled for, packed into two bits.
    private var appliedFnTapKey: Int?
    /// Whether the tray's "Cancelled dictation, Copy" row is in the Recent Transcripts submenu.
    private var renderedCancelledRow = false
    /// System uptime before which a refused tap is not tried again.
    private var fnTapRetryAt: TimeInterval = 0
    /// The key `agentHotkeyManager` is currently installed for, so the reconcile on
    /// the refresh tick is a no-op unless the preference actually changed.
    private var installedAgentHotkey: HotkeyManager.HotkeyOption?
    /// Esc-to-dismiss for the agent bands. Two monitors because a global one never
    /// sees events while our own panel is key.
    private var escKeyMonitorGlobal: Any?
    private var escKeyMonitorLocal: Any?
    private let permissionsManager = PermissionsManager()
    private lazy var viewModel = DictationViewModel(
        hotkeyUpdater: { [weak self] hotkey in
            self?.hotkeyManager?.setHotkey(hotkey)
            // Now, not on the next tick: a tap left up after the key moved would
            // keep swallowing a Globe key that is no longer ours.
            self?.reconcileFnKeyTap()
        }
    )
    private let transcriptionServer = RemoteTranscriptionServer()
    private lazy var meshCoordinator = MeshCoordinator(
        state: viewModel.state,
        server: transcriptionServer
    )
    /// Background backup of usage rollups to the dashboard. Clerk-free itself —
    /// we inject the signed-in identity here (App layer owns auth). Driven off
    /// the refresh loop; the local `usageStore` is always the source of truth.
    private lazy var usageSync = UsageSyncClient(
        store: viewModel.state.usageStore,
        identity: { [weak self] in await self?.currentUsageIdentity() }
    )
    /// Background backup + cross-device pull of notes & reminders. Same identity
    /// injection as usage sync; local `notesStore` is the source of truth.
    private lazy var notesSync = NotesSyncClient(
        store: viewModel.state.notesStore,
        identity: { [weak self] in await self?.currentUsageIdentity() }
    )
    /// Owns the single looping-alarm alert window. Created lazily on first fire.
    private let alarmController = AlarmController()
    private var pillWindow: DictationPillWindow?
    /// The hover quick-actions band. Watches the notch on its own slow timer and is
    /// only on screen while open, so it never sits over the menu bar.
    private var quickActionsWindow: NotchQuickActionsWindow?
    private var crewRail: AgentRailPanel?
    private var appliedCrewRunning = false
    private var appliedCrewItems: [AgentRailItem] = []
    private var bluetoothInputMonitor: BluetoothInputMonitor?
    private var onboardingWindow: NotchOnboardingWindow?
    /// The sign-in window. Nil until first asked for; reused thereafter. A person
    /// can close it and keep dictating (owner decision D2, 2026-11-27).
    private var authGateWindow: AuthGateWindow?
    /// When the launch began, for `SessionResolution`.
    private let launchedAt = Date()
    /// Latched once the launch knows who is signed in (or has stopped waiting),
    /// so setup and the first update check run exactly once.
    private var didSettleLaunch = false
    /// Whether the account-scoped services (coding agents, the day row, call
    /// detection) are running. They follow the session in both directions.
    private var accountServicesRunning = false
    /// The account the last silent update check was made for, `""` when signed out.
    /// `BetaAccess` reads the session, so a check made before it settles would miss
    /// the beta channel, and a new account needs its own check.
    private var updateCheckedFor: String?
    /// Set when the user taps **Sign Out**. Overrides the dev-build auth bypass
    /// so an explicit sign-out actually re-gates the app (otherwise the reconcile
    /// tick would immediately let a `.dev` build back in). Cleared on the next
    /// real sign-in. In-memory only, so a relaunch restores the dev convenience.
    private var userDidSignOut = false
    /// Set by `signOut()` until Clerk's call returns or `SignOutHold.limit`
    /// passes. While it is set the gate stays up and nothing behind it opens:
    /// `isSignedIn` is false and `reconcileAuthGate()` only hides. In-memory only.
    private var signOutHold = SignOutHold()
    /// True while the surfaces made of an account's data (the hover band, the
    /// meeting live window) are down. Starts true: nobody has signed in yet.
    /// Tracks the signed-out↔signed-in transition so we hide / reveal them exactly
    /// once instead of every 0.5s reconcile tick.
    private var appSurfacesHidden = true
    private var statusRefreshTimer: Timer?
    private var settingsItem: NSMenuItem?
    /// The tray's two account items. Exactly one shows: Sign Out with a session,
    /// Sign In… without one.
    private var signInItem: NSMenuItem?
    private var signOutItem: NSMenuItem?
    private var statusHeader: NSMenuItem?
    private var startItem: NSMenuItem?
    private var stopItem: NSMenuItem?
    private var cancelItem: NSMenuItem?
    /// "Take Meeting Notes" / "Stop Meeting Notes" — one item whose title follows
    /// the meeting state. Hidden only if `FeatureFlags.meetingNotesAvailable` closes the feature.
    private var meetingItem: NSMenuItem?
    private var appliedMeetingItemTitle: String?
    /// Pause or resume the user's endpoint. Hidden until one is set and agreed to.
    private var endpointItem: NSMenuItem?
    /// nil while hidden, so the first tick that shows it writes the title.
    private var appliedEndpointItemTitle: String?
    /// Pause or resume the connected tool. Hidden until one is allowed.
    private var connectedToolItem: NSMenuItem?
    private var appliedConnectedToolItemTitle: String?
    private var pasteLastItem: NSMenuItem?
    private var historyMenu: NSMenu?
    private var historyMenuItem: NSMenuItem?
    private var historySeparator: NSMenuItem?
    private var renderedHistoryIDs: [UUID] = []
    /// The coding-agent section of the tray menu, and the signature of what is
    /// currently drawn in it. Change-guarded like the history submenu: this is
    /// rebuilt on a 0.5s tick, and the answer is identical on nearly every one.
    private var agentsMenu: NSMenu?
    private var agentsMenuItem: NSMenuItem?
    private var renderedAgentRows: [String] = []

    /// Sparkle auto-updater. `startingUpdater: true` begins scheduled update
    /// checks (gated by `SUEnableAutomaticChecks` in Info.plist) against the
    /// `SUFeedURL` appcast, verified with the `SUPublicEDKey`.
    private lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: self,
        userDriverDelegate: self
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Analytics first, because it installs the crash handler.
        //
        // The rest of this method is the launch work most likely to crash — the
        // engine graph, Metal warm-up, the MLX model — and a handler installed
        // after it would miss exactly the crashes worth catching. Read straight
        // from `UserDefaults` rather than `viewModel.state`, which would force
        // the lazy view model up here and reorder launch. No-op, and no handler,
        // when the user has analytics off.
        Analytics.shared.configure(enabled: AppState.persistedAnalyticsEnabled)

        // Did the *previous* run crash? Consumes the sentinel, then scans for the
        // OS's own report off-main. Must run before `markLaunch` overwrites it.
        CrashReporter.reportPreviousCrashIfNeeded()
        CrashReporter.markLaunch()

        // Configure Clerk before anything reads `Clerk.shared`. Dictation does not
        // wait for it: a person can dictate before sign-in (owner decision D2,
        // 2026-11-27). Sign-in gates sync, the assistant and the beta track (see
        // `AccountFeature`, reconcileAuthGate). No-op if no publishable key is set,
        // and sign-in then shows a setup message.
        ClerkConfig.configureIfPossible()

        // Sync the Settings "Open at login" toggle with the OS Login Items state
        // (the user may have changed it in System Settings while we were quit) —
        // and re-register if an app update replaced the bundle and the OS dropped
        // the registration, which otherwise silently stops us opening at login.
        LaunchAtLogin.shared.reconcileOnLaunch()

        // The app is light-only — there is no dark mode and no appearance
        // preference. This has to be *pinned* rather than left alone: with a nil
        // appearance the windows inherit the Mac's setting, so a user in system
        // dark mode would get dark AppKit chrome (menus, text fields, scrollers,
        // focus rings) around our paper-ground tokens. Setting it on `NSApp`
        // cascades to every window we create, and the notch bands opt back out by
        // pinning `.darkAqua` on their own panels — they sit on the physical
        // bezel, which is a hardware fact rather than a mode.
        NSApp.appearance = NSAppearance(named: .aqua)

        setupMainMenu()
        setupStatusItem()
        setupWindow()
        setupPill()
        setupHotkey()
        viewModel.state.meetings.requestNotes = { [weak self] in self?.startMeetingNotes() }
        startStatusRefreshLoop()

        // Sparkle's gentle "update available" reminder posts a macOS
        // notification. The delegate is required so the banner shows even while
        // the app is active (willPresent) and tapping it triggers the update
        // (didReceive) — without it the notification is suppressed/inert. The
        // authorization *request* is deferred below: when onboarding runs, its
        // Notifications step owns the prompt so it doesn't surprise the user
        // before the window even appears.
        let notificationCenter = UNUserNotificationCenter.current()
        notificationCenter.delegate = self

        // Touch the lazy updater so it starts now (startingUpdater: true) and
        // runs scheduled background checks. Without this it would only be
        // created on a manual "Check for Updates…", so automatic update
        // notifications would never fire.
        _ = updaterController

        // Create the background download session now, before any model prep
        // asks for a download. On relaunch this lets `nsurlsessiond` replay
        // completion events for transfers it finished while we were quit — moving
        // finished archives into place — so a subsequent download() sees the file
        // already present instead of racing and re-downloading it.
        _ = BackgroundFileDownloader.shared

        // Dev-only: when WM_EVAL_CASES is set, grade the real pipeline over those
        // cases and write results.json, then leave the app running for inspection.
        if ProcessInfo.processInfo.environment["WM_EVAL_CASES"] != nil {
            Task { await EvalRunner.runIfRequested() }
        }

        // Dev-only: when WM_LAB_BENCH is set, run that Model Lab suite against
        // the named models, print the table, and exit. The bench cannot run under
        // `swift test` (MLX needs xcodebuild), so this is how it is proven.
        if LabHeadlessBench.isRequested {
            Task { await LabHeadlessBench.runIfRequested() }
        }

        // The launch signals themselves. `Analytics.shared.configure` already ran
        // at the top of this method (it installs the crash handler); this only
        // records the launch, which needs `permissionsManager` and so belongs
        // after setup.
        reportLaunchAnalytics()

        // What dictation needs starts now, signed in or not: Clerk restores a
        // saved session asynchronously, and nothing here depends on the answer.
        // The refresh-loop reconcile settles the rest (setup, the account's
        // services) once it knows who is signed in.
        startDictationServices()
        reconcileAuthGate()
    }

    /// True once the user is signed in with a real Clerk session, and false while a
    /// sign-out is on the network. Sync, the assistant and the beta track ask
    /// `AccountFeature` with it. Dictation does not (owner decision D2, 2026-11-27).
    private var isSignedIn: Bool {
        !signOutHold.inFlight && ClerkConfig.isConfigured && Clerk.shared.user != nil
    }

    /// Identity for the usage-sync client: the Clerk user id plus a fresh session
    /// token (best-effort — a nil token falls back to the dashboard's shared-token
    /// gate). Returns nil when not signed in, so sync silently no-ops until then.
    private func currentUsageIdentity() async -> (userId: String, token: String?)? {
        guard ClerkConfig.isConfigured, let user = Clerk.shared.user else { return nil }
        let token: String? = try? await Clerk.shared.session?.getToken()
        return (user.id, token)
    }

    /// Show the sign-in window (idempotent — never steals focus if it's already
    /// up, so a second tap on a sign-in prompt is harmless). It opens only when
    /// the person asks: from the tray, Settings or the notch prompt. They can
    /// close it and keep dictating.
    private func presentAuthGate() {
        if authGateWindow == nil {
            authGateWindow = AuthGateWindow(onRetry: { [weak self] in
                // Re-attempt configuration (idempotent) and re-evaluate the session,
                // so the offline/not-loaded Retry button actually tries again.
                ClerkConfig.configureIfPossible()
                self?.reconcileAuthGate()
            })
        }
        guard let gate = authGateWindow, !gate.isVisible else { return }
        gate.show()
    }

    /// Gate for every capture entry point (hotkey, tray, setup, the mic cards): a
    /// press records, signed in or not. It asks the policy table rather than
    /// returning true, so a change to `AccountFeature.dictation` re-gates all of
    /// them at once.
    private func ensureCanDictate() -> Bool {
        AccountFeature.dictation.isAllowed(signedIn: isSignedIn)
    }

    /// Gate for what the assistant reaches: the fn + control chord, the
    /// coding-agent key and meeting notes. Signed out it answers false, and the
    /// caller says so on the notch (`DictationViewModel.refuseForSignIn`).
    private func ensureCanUseAssistant() -> Bool {
        AccountFeature.assistant.isAllowed(signedIn: isSignedIn)
    }

    /// The onboarding capture gate, run after `ensureCanDictate()` on every
    /// capture path. It reads the key and the beat, never the words: on beats 1
    /// to 3, and on Ready with the microphone off or the engine not ready, the
    /// press records nothing and its gesture resets (else a double-tap here
    /// leaves the key latched hands-free, and the next hold on Ready ends that
    /// latch instead of starting). On Ready with the microphone on and the
    /// engine ready, the band is cut and the caller records in the same call,
    /// so the first word is kept.
    private func onboardingAllowsCapture() -> Bool {
        guard let onboardingWindow else { return true }
        let decision = OnboardingCaptureDecision.resolve(
            onboardingOpen: true, step: onboardingWindow.step, micGranted: onboardingWindow.micGranted,
            engineReady: onboardingWindow.engineReady)
        return OnboardingCaptureDecision.apply(
            decision,
            micCheckListening: onboardingWindow.micCheckListening,
            resetGesture: { hotkeyManager?.resetGesture() },
            noteSwallowedPress: { onboardingWindow.noteSwallowedPress() },
            handOff: { onboardingWindow.handOff() })
    }

    /// Reconcile the account against the current Clerk session. Driven both once at
    /// launch and from the 0.5s status refresh loop (our @Observable→AppKit
    /// bridge), so sign-in/sign-out take effect without any Clerk callback.
    ///
    /// Signed out is a working state, not a locked one (owner decision D2,
    /// 2026-11-27): dictation, setup and the local history run, and only what is
    /// made of an account waits for one. There is no bypass: the account's stores,
    /// sync, the assistant and the beta track open only on a real Clerk session.
    private func reconcileAuthGate() {
        viewModel.setAccountSignedIn(isSignedIn)
        // A sign-out still on the network: Clerk's user stays set until it
        // returns, and the signed-in branch below would reveal the account again.
        guard !signOutHold.inFlight else { hideAccountSurfaces(); return }
        let user = ClerkConfig.isConfigured ? Clerk.shared.user : nil
        // Still loading a persisted session: every user looks signed out until
        // Clerk answers, so wait, but only for `SessionResolution.grace`.
        guard SessionResolution.isResolved(
            sessionLoaded: !ClerkConfig.isConfigured || user != nil || Clerk.shared.isLoaded,
            secondsSinceLaunch: Date().timeIntervalSince(launchedAt))
        else { return }
        settleLaunchIfNeeded()
        checkForUpdateInformationIfAccountChanged(userID: user?.id)
        if let user {
            // A real sign-in clears the manual sign-out latch and closes the
            // sign-in window if it was up.
            userDidSignOut = false
            authGateWindow?.close()
            startAccountServices()
            revealAccountSurfaces()
            // Scope usage stats to this account (idempotent — only reloads on a
            // change), so the Insights dashboard shows just their numbers.
            viewModel.state.usageStore.activate(userID: user.id)
            viewModel.state.notesStore.activate(userID: user.id)
            viewModel.state.connectorStore.activate(userID: user.id)
            viewModel.state.agentMemory.activate(userID: user.id)
            // Attach the account to analytics on the same reconcile that scopes the
            // stores, so the two can never disagree about who is signed in.
            // `identify` is idempotent, which it has to be — this runs twice a
            // second for the life of the session.
            Analytics.shared.identify(
                AnalyticsAccount(
                    id: user.id,
                    email: user.primaryEmailAddress?.emailAddress,
                    // Clerk leaves both name halves optional, and a first name with
                    // no last name is common; join what exists rather than
                    // rendering "Jane nil".
                    name: [user.firstName, user.lastName]
                        .compactMap { $0 }
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                )
            )
        } else {
            // Signed out — take the account's surfaces down and drop the loaded
            // account so neither the UI nor their stats outlive the session. All of
            // it is idempotent, because this runs on every tick.
            stopAccountServices()
            hideAccountSurfaces()
            viewModel.state.usageStore.deactivate()
            viewModel.state.notesStore.deactivate()
            viewModel.state.connectorStore.deactivate()
            viewModel.state.agentMemory.deactivate()
            // Drop the person too, or the next user of this Mac inherits the last
            // one's profile.
            Analytics.shared.resetIdentity()
        }
    }

    /// Bring the remote transcription listener in line with the user's opt-in.
    ///
    /// Idempotent: `start()` returns early when already listening and `stop()`
    /// when already stopped, so this is safe to call on every refresh tick. That
    /// is how a Settings toggle takes effect without an app restart — and, more
    /// importantly, how switching it *off* actually closes the socket.
    private func reconcileRemoteServer() {
        if viewModel.state.remoteDictationEnabled {
            transcriptionServer.start()
        } else {
            transcriptionServer.stop()
        }
    }

    /// What dictation needs, started once at launch for everyone. Held behind the
    /// sign-in gate until D2 (owner decision, 2026-11-27); a person who has not
    /// signed in now dictates, so the speech model downloads for them too.
    private func startDictationServices() {
        // Voice engine: download only if the model isn't already on disk, else
        // just load it. Runs in parallel with the single-step permissions
        // screen — model prep only needs the network, not mic/accessibility.
        viewModel.prepareDefaultEngineOnLaunch()

        // Advertise the LAN transcription service so a paired phone can stream
        // audio here and use this Mac's models — but only if the user asked for
        // it. This is opt-in (default off): it opens a listening socket, and it
        // used to start for every install unconditionally. `reconcileRemoteServer`
        // on the refresh tick picks up later toggles.
        reconcileRemoteServer()
        // Discover other Macs running Typing.sucks on the network (the mesh).
        // Gated on the same answer as the Nearby Macs page: while that page reads
        // "Coming soon", nothing may browse Bonjour or use Bluetooth in its name —
        // it raised Local Network and Bluetooth prompts for a feature nobody can open.
        if SettingsSection.mesh.isAvailable { meshCoordinator.start() }
    }

    /// Once the launch knows who is signed in (or has stopped waiting): setup for
    /// that account, or for this Mac when nobody is. Past setup: the quiet
    /// notification prompt (setup never asks; the next launch does) + open
    /// Settings if the model still needs install (progress lives in Settings / the
    /// notch, not a done step).
    private func settleLaunchIfNeeded() {
        guard !didSettleLaunch else { return }
        didSettleLaunch = true
        if showOnboardingIfPending() != .show {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
            if !viewModel.state.selectedEngine.isInstalled {
                showWindow()
            }
        }
    }

    /// Start what is made of an account: coding agents, the day row and call
    /// detection. All three are dormant until now so `swift test` and the headless
    /// renderer never open a socket, read the calendar or poll Core Audio. They
    /// follow the session: `stopAccountServices` takes them down on sign-out, and a
    /// later sign-in starts them again.
    private func startAccountServices() {
        guard !accountServicesRunning else { return }
        accountServicesRunning = true
        // Watch for coding agents on this Mac. If no kunai answers on loopback the
        // poll finds nothing and the surface stays dark, which is the correct
        // outcome on almost every install.
        viewModel.state.agents.start()

        // Read the calendar and start ranking the day. With no calendar grant it
        // reads nothing and the ambient row simply never appears.
        viewModel.state.now.start()

        // Watch for calls (Slack huddle, Teams, Zoom, a Meet tab) so the notch can
        // offer to take notes. A no-op only if `FeatureFlags.meetingNotesAvailable`
        // closes the feature. Meeting notes are the account's, so detection waits
        // for an account.
        viewModel.state.meetings.start(state: viewModel.state)
    }

    /// The signed-out half of `startAccountServices`. The day belongs to the account
    /// that was signed in, so stop reading it and clear what is held, or the next
    /// person to sign in sees the last one's meetings on the bezel. A meeting being
    /// recorded is not touched: ending it is the person's call, not a sign-out's.
    /// Call detection stops, so a signed-out person is not offered notes.
    private func stopAccountServices() {
        guard accountServicesRunning else { return }
        accountServicesRunning = false
        viewModel.state.agents.stop()
        viewModel.state.now.stop()
        viewModel.state.meetings.stopDetection()
    }

    /// Ask the appcast whether there is an update, without showing anything, once
    /// per account (or once signed out). `checkForUpdateInformation()` is the one
    /// Sparkle entry point that has no user driver behind it: it only fires the
    /// delegate callbacks below, which set `availableUpdateVersion` and light the
    /// sidebar card. It waits for the session to settle because `allowedChannels`
    /// reads the signed-in user's flag, so a check made before the session loads
    /// would miss the beta channel; a sign-in afterwards checks again, because the
    /// first check was made for stable.
    private func checkForUpdateInformationIfAccountChanged(userID: String?) {
        let key = userID ?? ""
        guard updateCheckedFor != key else { return }
        updateCheckedFor = key
        // No identity in the line: anything on this Mac can read the unified log.
        Log.auth.notice("Session resolved: \(userID == nil ? "signed out" : "signed in", privacy: .public)")
        // `Scripts/dev-install.sh` deletes the feed, and a check without one only
        // logs Sparkle's configuration error.
        guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        updaterController.updater.checkForUpdateInformation()
    }

    /// Opens setup, with the stage, for an account that has not finished it, or for
    /// this Mac when nobody is signed in. Also the migration for existing installs:
    /// a scope with no record that has already granted the core permissions is
    /// seeded as seen. Runs on the launch path and on every reveal after a
    /// sign-in, so a sign-out mid-way gives the same unfinished account a new
    /// window at beat 1.
    @discardableResult
    private func showOnboardingIfPending() -> OnboardingLaunchDecision {
        let userID = currentOnboardingUserID()
        let decision = OnboardingLaunchDecision.resolve(
            userID: userID,
            micGranted: permissionsManager.microphoneStatus() == .granted,
            accessibilityGranted: permissionsManager.accessibilityGranted(),
            signOutInFlight: signOutHold.inFlight)
        switch decision {
        case .seedAsSeen:
            if let userID { OnboardingProgress.markSeen(OnboardingStep.allCases.map(\.id), userID: userID) }
        case .show:
            showOnboarding(userID: userID)
        case .skip:
            break
        }
        return decision
    }

    /// The scope onboarding progress is kept under: the signed-in Clerk user, which
    /// mirrors the identity `usageStore.activate(userID:)` uses, or this Mac's own
    /// signed-out scope. Setup needs no account, so a signed-out person finishes it.
    private func currentOnboardingUserID() -> String? {
        Clerk.shared.user?.id ?? OnboardingProgress.signedOutScope
    }

    /// Sign the current user out. The app then carries on signed out: dictation
    /// still works, and what is made of the account goes down at once, so there's
    /// no half-second window where the last account's data is still on screen.
    @objc
    private func signOut() {
        // The hold keeps the account's surfaces down, and `isSignedIn` false, until
        // Clerk's call returns.
        let hold = signOutHold.begin()
        userDidSignOut = true
        viewModel.setAccountSignedIn(false)
        hideAccountSurfaces()
        viewModel.state.usageStore.deactivate()
        viewModel.state.notesStore.deactivate()
        viewModel.state.connectorStore.deactivate()
        viewModel.state.agentMemory.deactivate()
        // The assistant's run, card and last answer belong to that account too.
        viewModel.handleSignOut()
        // The day belongs to the account that was signed in — stop reading it and
        // clear what is held, or the next person to sign in sees the last one's
        // meetings on the bezel.
        stopAccountServices()
        Task {
            do {
                try await Clerk.shared.auth.signOut()
            } catch {
                // Offline, the session stays: the reconcile below reveals the
                // app signed in again, as before the hold existed.
                Log.auth.error("Sign out failed: \(error.localizedDescription, privacy: .public)")
            }
            // Reconcile picks up the cleared session and carries on signed out.
            if self.signOutHold.end(hold) { self.reconcileAuthGate() }
        }
        // The bound: a stalled network must not hold the account's surfaces down
        // with no end.
        Task {
            try? await Task.sleep(nanoseconds: UInt64(SignOutHold.limit * 1_000_000_000))
            guard self.signOutHold.end(hold) else { return }
            Log.auth.error("Sign out still waiting after \(Int(SignOutHold.limit), privacy: .public) s; hold released")
            self.reconcileAuthGate()
        }
    }

    /// Take down every surface made of an account's data, so nothing of it is
    /// viewable once the session is gone: Settings (notes, connectors, usage), the
    /// hover band and the meeting live window. The dictation pill stays: dictation
    /// does not need an account (owner decision D2, 2026-11-27).
    /// Idempotent via `appSurfacesHidden`, so the 0.5s reconcile tick can call it
    /// freely while signed out. The optionals no-op where a surface doesn't exist.
    private func hideAccountSurfaces() {
        guard !appSurfacesHidden else { return }
        appSurfacesHidden = true
        window?.orderOut(nil)
        // Released, not kept, and not marked seen: setup was shown for the account
        // that left, so the next sign-in of an unfinished account makes a new
        // window at beat 1.
        if onboardingWindow != nil { dismissOnboarding() }
        // Nothing of the account's data may be reachable, and the band is made of
        // exactly that. The suspend setup put on it ends with the window, or the
        // hover band would never open again after the next sign-in.
        quickActionsWindow?.stop()
        quickActionsWindow?.resume()
        viewModel.state.meetings.hideLiveWindow()
        crewRail?.update(items: [])
        appliedCrewItems = []
    }

    /// Starts or stops the Crew feed and keeps the rail in step with it. Dev builds
    /// only. Every AppKit write is change-guarded, because the tray tick calls this
    /// twice a second.
    private func reconcileCrewRail() {
        let state = viewModel.state
        let crew = state.agents.crew
        // The reader also runs while the console is on screen, so the page works with the
        // faces off. A closed or minimised window keeps its page in memory, so its `onDisappear`
        // may not fire: the window decides.
        let consoleOpen = state.crewConsoleOpen && window?.isVisible == true
        let want = FeatureFlags.crewAvailable && (state.crewFacesEnabled || consoleOpen)
            && !appSurfacesHidden && onboardingWindow == nil
        if want != appliedCrewRunning {
            if want { crew.start() } else { crew.stop() }
            appliedCrewRunning = want
        }
        if crew.showLeadWhenIdle != state.crewFacesAlwaysShow { crew.showLeadWhenIdle = state.crewFacesAlwaysShow }
        // The rail shows faces only when the person asked for them.
        let items = want && state.crewFacesEnabled ? crew.items : []
        guard items != appliedCrewItems else { return }
        if crewRail == nil && !items.isEmpty {
            // A click on a face shows the question that waits, else the last result.
            crewRail = AgentRailPanel { [weak self] _ in self?.viewModel.state.agents.crewRuns.showLast() }
        }
        crewRail?.update(items: items)
        appliedCrewItems = items
    }

    /// Bring the account's surfaces back after a sign-in: the hover band, and
    /// setup if the account has not finished it. The Settings window is
    /// intentionally left closed (the user opens it explicitly). Setup owns the
    /// notch until `dismissOnboarding()` gives it back.
    private func revealAccountSurfaces() {
        guard appSurfacesHidden else { return }
        appSurfacesHidden = false
        if onboardingWindow == nil { showOnboardingIfPending() }
        quickActionsWindow?.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Closing the settings (or any) window must NOT quit — the menu-bar tray
        // and Dock icon are the persistent surface so dictation stays available
        // in the background (hotkeys, pill, mesh, model downloads). Minimize /
        // Hide / close all leave the process running; only Quit ends it.
        false
    }

    /// A meeting in progress is asked about first: its alert can still cancel the quit,
    /// and `MlxWorkGate.holdQuit` refuses MLX work for good once it runs. Every way out
    /// then waits for MLX (policy and timeout in `MlxWorkGate`), because exiting under a
    /// running generation crashes MLX on the way out.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let meeting = viewModel.state.meetings.confirmQuit { Self.replyAfterMlx(sender) }
        guard meeting == .terminateNow else { return meeting }
        return MlxWorkGate.shared.holdQuit { sender.reply(toApplicationShouldTerminate: true) }
            ? .terminateLater : .terminateNow
    }

    /// The end of a held quit: the meeting's notes pass can still be generating when
    /// its time limit replies, so this waits for MLX too.
    private static func replyAfterMlx(_ sender: NSApplication) {
        let held = MlxWorkGate.shared.holdQuit { sender.reply(toApplicationShouldTerminate: true) }
        if !held { sender.reply(toApplicationShouldTerminate: true) }
    }

    /// Silence any answer still being read aloud.
    ///
    /// **Not optional.** Speech plays out of process (`speechsynthesisd` for the system
    /// voice), so quitting mid-utterance can leave the Mac talking after the app is
    /// gone — with nothing left on screen to explain it or any way to stop it.
    func applicationWillTerminate(_ notification: Notification) {
        statusRefreshTimer?.invalidate()
        statusRefreshTimer = nil
        fnKeyTap?.stop()
        bluetoothInputMonitor?.stop()
        viewModel.shutdown()
        viewModel.stopSpeaking()
        // Whatever we paused for a dictation goes back to playing — otherwise
        // quitting mid-session leaves the speakers silent with nothing left running
        // to explain why.
        viewModel.releaseHeldMedia()
        // A meeting being recorded cannot be mixed or transcribed in the time a
        // quit allows, so its temporary tracks are deleted rather than left behind.
        viewModel.state.meetings.discardForTermination()
        // The other half of crash detection. macOS calls this for ⌘Q, the tray
        // Quit item, and logout — but never for a crash, which is precisely the
        // discrimination `CrashReporter` relies on. A Force Quit skips it too and
        // is therefore reported as an unclean exit with `hasReport=false`.
        CrashReporter.markCleanExit()
    }

    /// Fire the launch-time analytics signals. No-ops entirely when the user
    /// hasn't opted in (the `Analytics` wrapper gates every send).
    private func reportLaunchAnalytics() {
        Analytics.shared.send(.appLaunched)
        Analytics.shared.send(.permissionState(
            accessibility: permissionsManager.accessibilityGranted(),
            microphone: permissionsManager.microphoneStatus() == .granted
        ))
        // Fired only on the first launch after an update; commits the version
        // regardless, so opting in later never reports a stale update.
        if let from = AnalyticsIdentity.consumeVersionChange() {
            Analytics.shared.send(.updateInstalled(from: from, to: AnalyticsIdentity.currentVersion))
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    @objc
    private func statusButtonClicked(_ sender: NSStatusBarButton) {
        // Menu is attached via item.menu — let AppKit handle it. This stub
        // exists so the button has a target and accepts both mouse buttons.
    }

    /// Shed lives in the main window's Coding tab, not in a window of its own.
    @objc private func showCodingTab() {
        viewModel.state.requestedSettingsSection = .coding
        showWindow()
    }

    /// Standard Dock-app menu bar. Without it, a `.regular` app has no working
    /// Cmd-Q or Edit shortcuts (cut/copy/paste/select-all/undo) — the latter
    /// matter for the custom-words editor. The tray menu stays the primary surface.
    private func setupMainMenu() {
        ShedLink.showCodingTab = { [weak self] in self?.showCodingTab() }
        let appName = "Typing.sucks"
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(
            withTitle: "About \(appName)",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let settings = appMenu.addItem(withTitle: "Settings…", action: #selector(showWindow), keyEquivalent: ",")
        settings.target = self
        let coding = appMenu.addItem(withTitle: "Coding", action: #selector(showCodingTab), keyEquivalent: "")
        coding.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Hide \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(
            withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        NSApp.mainMenu = mainMenu
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "WhisperMaster.StatusItem"
        item.behavior = []
        item.isVisible = true

        if let button = item.button {
            button.image = BrandAsset.trayTemplateImage(points: 18) ?? Self.statusImage(symbol: "waveform")
            button.imagePosition = .imageOnly
            button.toolTip = "Typing.sucks"
            button.target = self
            button.action = #selector(statusButtonClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let menu = NSMenu()
        // Keep the menu a steady width so it doesn't jump around as the status
        // header / history previews change length.
        menu.minimumWidth = 300

        let header = NSMenuItem(title: "Typing.sucks", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        statusHeader = header

        menu.addItem(.separator())

        let settings = NSMenuItem(
            title: "Settings…",
            action: #selector(showWindow),
            keyEquivalent: ","
        )
        menu.addItem(settings)
        settingsItem = settings

        menu.addItem(
            NSMenuItem(
                title: "Reopen Onboarding…",
                action: #selector(showOnboardingFromMenu),
                keyEquivalent: ""
            )
        )

        // Wired to the Sparkle updater (not self) after the blanket target
        // assignment below.
        let updates = NSMenuItem(
            title: "Check for Updates…",
            action: nil,
            keyEquivalent: ""
        )
        menu.addItem(updates)

        menu.addItem(.separator())

        let pasteLast = NSMenuItem(
            title: "Paste Last Transcript",
            action: #selector(pasteLast),
            keyEquivalent: "v"
        )
        pasteLast.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(pasteLast)
        pasteLastItem = pasteLast

        let historyItem = NSMenuItem(
            title: "Recent Transcripts",
            action: nil,
            keyEquivalent: ""
        )
        let historySub = NSMenu()
        historyItem.submenu = historySub
        menu.addItem(historyItem)
        historyMenu = historySub
        historyMenuItem = historyItem

        // **The agents' entry point that is not a shortcut.** The glance opens with a
        // user-chosen key that is off by default, so on a fresh install there was no
        // way to reach the sessions at all. The tray is always there, needs nothing
        // configured, and is where people already look to see what an app is doing.
        // It hides itself when kunai is not running, so a Mac without one is
        // unchanged.
        let agentsItem = NSMenuItem(title: "Coding Agents", action: nil, keyEquivalent: "")
        let agentsSub = NSMenu()
        agentsItem.submenu = agentsSub
        agentsItem.isHidden = true
        menu.addItem(agentsItem)
        agentsMenu = agentsSub
        agentsMenuItem = agentsItem

        let separator = NSMenuItem.separator()
        menu.addItem(separator)
        historySeparator = separator

        let start = NSMenuItem(
            title: "Start Recording",
            action: #selector(startRecording),
            keyEquivalent: ""
        )
        menu.addItem(start)
        startItem = start

        let stop = NSMenuItem(
            title: "Stop Recording",
            action: #selector(stopRecording),
            keyEquivalent: ""
        )
        menu.addItem(stop)
        stopItem = stop

        let meeting = NSMenuItem(
            title: "Take Meeting Notes",
            action: #selector(toggleMeetingNotes),
            keyEquivalent: ""
        )
        meeting.isHidden = !FeatureFlags.meetingNotesAvailable
        menu.addItem(meeting)
        meetingItem = meeting

        let endpoint = NSMenuItem(
            title: "Pause Your Endpoint",
            action: #selector(toggleEndpointPause),
            keyEquivalent: ""
        )
        endpoint.isHidden = true
        menu.addItem(endpoint)
        endpointItem = endpoint

        let connectedTool = NSMenuItem(
            title: "Pause Connected Tool",
            action: #selector(toggleConnectedToolPause),
            keyEquivalent: ""
        )
        connectedTool.isHidden = true
        menu.addItem(connectedTool)
        connectedToolItem = connectedTool

        let cancel = NSMenuItem(
            title: "Cancel Voice Engine Setup",
            action: #selector(cancelVoiceEngineSetup),
            keyEquivalent: ""
        )
        menu.addItem(cancel)
        cancelItem = cancel

        menu.addItem(.separator())
        // One of the two shows (`refreshStatusItem`): Sign In… while there is no
        // session, Sign Out with one.
        let signInMenuItem = NSMenuItem(
            title: "Sign In…",
            action: #selector(signIn),
            keyEquivalent: ""
        )
        menu.addItem(signInMenuItem)
        signInItem = signInMenuItem
        let signOutMenuItem = NSMenuItem(
            title: "Sign Out",
            action: #selector(signOut),
            keyEquivalent: ""
        )
        signOutMenuItem.isHidden = true
        menu.addItem(signOutMenuItem)
        signOutItem = signOutMenuItem
        menu.addItem(
            NSMenuItem(
                title: "Quit Typing.sucks",
                action: #selector(quitApp),
                keyEquivalent: "q"
            )
        )

        menu.items.forEach { $0.target = self }

        // The updater owns its own validation/handling, so point this item at
        // the Sparkle controller instead of the app delegate.
        updates.target = self
        updates.action = #selector(checkForUpdates(_:))

        item.menu = menu
        statusItem = item
    }

    private static func statusImage(symbol: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        guard let image = NSImage(
            systemSymbolName: symbol,
            accessibilityDescription: "Typing.sucks"
        )?.withSymbolConfiguration(config) else {
            return nil
        }
        image.isTemplate = true
        return image
    }

    private func startStatusRefreshLoop() {
        statusRefreshTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshStatusItem()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        statusRefreshTimer = timer
        refreshStatusItem()
    }

    private func refreshStatusItem() {
        // Flip the sign-in gate in step with the Clerk session — this timer is
        // our bridge from Clerk's @Observable state to AppKit, same as for
        // AppState below.
        reconcileAuthGate()
        reconcileCrewRail()

        // Hand the user's music back once the whole exchange is over (the pause itself
        // happens on the key press, in `startRecording`). **Above the tray guard on
        // purpose:** giving the speakers back cannot depend on the menu bar having a
        // status item — an early return there would leave the Mac silent with no way
        // to explain it.
        viewModel.reconcileMediaPlayback()

        guard let item = statusItem, let button = item.button else { return }
        let state = viewModel.state

        let (symbol, tooltip, headerText) = trayAppearance(for: state)
        // **Only write the tray icon when it actually changes.** This runs twice a
        // second for the life of the process; reassigning `button.image` every tick
        // built a fresh `NSImage` each time and pushed a status-item update through
        // the menu-bar server for a picture that is identical ~99% of ticks. Same
        // reasoning as the other `applied…` caches above. (`nil` symbol → the brand logo, the
        // calm idle/ready state; active states keep their SF Symbol so status stays
        // glanceable.) The key is cached only on a successful assignment, so a failed
        // image lookup is retried on the next tick rather than latched.
        let iconKey = symbol ?? ""
        if appliedTrayIconKey != iconKey {
            if let symbol, let image = Self.statusImage(symbol: symbol) {
                button.image = image
                appliedTrayIconKey = iconKey
            } else if symbol == nil, let logo = BrandAsset.trayTemplateImage(points: 18) {
                button.image = logo
                appliedTrayIconKey = iconKey
            }
        }
        if appliedTrayTooltip != tooltip {
            appliedTrayTooltip = tooltip
            button.toolTip = tooltip
        }
        if appliedTrayHeader != headerText {
            appliedTrayHeader = headerText
            statusHeader?.title = headerText
        }

        // Change-guarded like the rest of the tick: this is a 0.5 s timer.
        let signedIn = isSignedIn
        if signOutItem?.isHidden == signedIn { signOutItem?.isHidden = !signedIn }
        if signInItem?.isHidden == !signedIn { signInItem?.isHidden = signedIn }
        startItem?.isEnabled = state.canStart
        stopItem?.isEnabled = state.canStop
        cancelItem?.isHidden = state.preparingEngine == nil
        let meetingTitle = state.meetings.isRecording ? "Stop Meeting Notes" : "Take Meeting Notes"
        if appliedMeetingItemTitle != meetingTitle {
            appliedMeetingItemTitle = meetingTitle
            meetingItem?.title = meetingTitle
        }
        let endpointTitle: String? = FeatureFlags.agentEndpointAvailable
            && state.agentEndpoint.hasConsent
            ? (state.agentEndpoint.paused ? "Resume Your Endpoint" : "Pause Your Endpoint")
            : nil
        if appliedEndpointItemTitle != endpointTitle {
            appliedEndpointItemTitle = endpointTitle
            endpointItem?.isHidden = endpointTitle == nil
            if let endpointTitle { endpointItem?.title = endpointTitle }
        }
        let connectedToolTitle: String? = FeatureFlags.agentEndpointAvailable
            && state.connectedTool.hasConsent
            ? (state.connectedTool.paused ? "Resume Connected Tool" : "Pause Connected Tool")
            : nil
        if appliedConnectedToolItemTitle != connectedToolTitle {
            appliedConnectedToolItemTitle = connectedToolTitle
            connectedToolItem?.isHidden = connectedToolTitle == nil
            if let connectedToolTitle { connectedToolItem?.title = connectedToolTitle }
        }

        // The notch panel is click-through except while the band takes a click, or the day
        // item's control is up (`NotchBand`, which holds the old list's exceptions). That can
        // last minutes, so the view marks the black fill and every passive part non-hittable.
        // The window follows the band by itself (`DictationPillWindow.followClicks`). This call
        // is the backstop for a band that ends on a clock.
        pillWindow?.setInteractive(state.notchWindowTakesClicks)

        // Keep the optional coding-agent key in step with the preference, and give
        // the menu bar back once a revealed session has been read.
        reconcileAgentHotkey()
        reconcileFnKeyTap()
        if state.agents.revealHasExpired() { state.agents.closeGlance() }
        reconcileAgentNudge()
        reconcileReadyNotice()

        // Drive gentle reminders off the same poll — a cheap, idle-gated check.
        viewModel.evaluateReminders()

        // Reconcile the optional cleanup model with its toggle (edge-triggered
        // inside, so this is a no-op unless the user just flipped it).
        viewModel.reconcileCleanupModel()

        // Mirror any changed usage rollups to the cloud (debounced + single-
        // flight inside; no-ops when the toggle is off, offline, or nothing
        // changed). The local store already has the data — this is just backup.
        // Sync is behind an account (`AccountFeature.sync`): with no session
        // nothing is sent, and the clients would not send it either.
        let syncAllowed = AccountFeature.sync.isAllowed(signedIn: isSignedIn)
        usageSync.syncIfNeeded(enabled: syncAllowed && state.usageSyncEnabled)

        // Notes & reminders: pull the account's items once per activation (so a
        // second Mac catches up), then mirror local changes up. Both are debounced
        // + single-flight inside; no-ops when the toggle is off or nothing changed.
        notesSync.pullIfNeeded(enabled: syncAllowed && state.notesSyncEnabled)
        notesSync.syncIfNeeded(enabled: syncAllowed && state.notesSyncEnabled)

        // Fire any reminders that have come due (poll-driven — the app is a
        // persistent menu-bar process, so this is the reliable path).
        fireDueReminders()

        // Retract the due reminder, the command confirmation and the "what's my day" answer
        // once their windows elapse, but only count the time each was on screen. A banner
        // that a dictation or a higher band hides keeps its clock, so it shows its full time
        // when it comes back, or is dropped once it has waited too long
        // (`AppState.holdTimedBanners`). A spoken answer's clock also holds while the voice
        // reads it: the band holds for exactly as long as the voice takes, and
        // `daySummaryWindow` then leaves a short tail to finish reading it.
        if state.activeDaySummary != nil, state.isSpeakingAnswer {
            state.daySummaryAt = Date()
        }
        state.holdTimedBanners()

        // Same for the meeting offer and "notes saved": an offer that ran out
        // behind a dictation or a higher band was never made.
        if !state.canShowMeetingBanner {
            state.meetings.holdBannerClocks()
        }

        // Retract the "nowhere to paste" hint once its display window elapses.
        if let at = state.undeliveredTranscriptAt,
           Date().timeIntervalSince(at) >= AppState.undeliveredBannerDuration {
            state.undeliveredTranscriptAt = nil
            state.undeliveredText = nil
        }

        // Drop an unanswered draft once its window elapses: it holds text from
        // another app, so it is not kept a moment longer than the band shows it.
        if let at = state.agentDraftAt,
           Date().timeIntervalSince(at) >= AppState.agentDraftDuration {
            state.agentDraftAt = nil
            state.agentDraft = nil
        }

        // Retract the polished-transcript beat once its window elapses.
        if let at = state.polishedAt,
           Date().timeIntervalSince(at) >= AppState.polishedBeatDuration {
            state.polishedText = nil
            state.polishedAt = nil
        }

        // Retract the "learned a word" confirmation once its window elapses.
        if let at = state.learnedTermAt,
           Date().timeIntervalSince(at) >= AppState.learnedBannerDuration {
            state.learnedTerm = nil
            state.learnedTermAt = nil
        }

        // Retract the "smart cleanup is ready" confirmation once its window elapses.
        if let at = state.cleanupModelReadyAt,
           Date().timeIntervalSince(at) >= AppState.cleanupReadyBannerDuration {
            state.cleanupModelReadyAt = nil
        }

        // Retract the success "delivered" checkmark once its brief window elapses
        // (nil-ing it drives the pill re-render + retract, like the hints above).
        if let at = state.deliveredAt,
           Date().timeIntervalSince(at) >= AppState.deliveredBeatDuration {
            state.deliveredAt = nil
        }

        // Backstop for the spoken answer's clock above: a speaking flag that never cleared would
        // pin the band open forever. Also enforces the utterance ceiling and applies a
        // voice/toggle change to whatever is playing right now. No-op most ticks, and it
        // deliberately doesn't construct a speaker for a user who never speaks answers.
        viewModel.reconcileSpeech()

        // Start/stop the listener as the remote-dictation opt-in changes, then
        // sync the "keep this Mac awake" opt-in. Both are transition-guarded, so
        // calling them every tick is cheap — the timer is our bridge from
        // @Observable state to AppKit.
        reconcileRemoteServer()
        transcriptionServer.setKeepAwakeAlways(state.keepAwakeForRemote)

        // Keep Apple Intelligence availability fresh so the Settings hint updates
        // live as the model finishes downloading. Only write on change.
        let aiStatus = AppleIntelligenceStatus.current
        if state.appleIntelligenceStatus != aiStatus {
            state.appleIntelligenceStatus = aiStatus
        }

        refreshHistoryMenu()
        refreshAgentsMenu()
    }

    /// Redraw the agents section, only when what it says has changed.
    private func refreshAgentsMenu() {
        guard let agentsMenu, let agentsMenuItem else { return }
        let controller = viewModel.state.agents
        let sessions = controller.sessions
        // Absent is the normal state: no kunai, no section. A greyed-out menu for a
        // server almost nobody runs is clutter on every other Mac.
        let visible = controller.isAvailable && !sessions.isEmpty
        if agentsMenuItem.isHidden == visible { agentsMenuItem.isHidden = !visible }
        guard visible else {
            if !renderedAgentRows.isEmpty {
                renderedAgentRows = []
                agentsMenu.removeAllItems()
            }
            return
        }

        let now = Date()
        let rows = sessions.map { "\($0.id)|\($0.repo)|\($0.statusLabel(now: now))" }
        // The elapsed stamp changes every second, so compare on the *state* rather
        // than the label — otherwise this rebuilds the menu twice a second forever,
        // which is exactly what the change guard exists to prevent.
        let signature = sessions.map {
            "\($0.id)|\($0.repo)|\($0.machineLabel)|\($0.state.rawValue)"
        }
        guard signature != renderedAgentRows else { return }
        renderedAgentRows = signature
        _ = rows

        agentsMenu.removeAllItems()
        for session in sessions {
            let item = NSMenuItem(
                title: Self.agentMenuTitle(for: session, now: now),
                action: #selector(openAgentSession(_:)),
                keyEquivalent: "")
            item.target = self
            item.representedObject = session.id
            if session.state == .awaitingPermission {
                item.image = NSImage(
                    systemSymbolName: "hand.raised.fill", accessibilityDescription: nil)
            }
            agentsMenu.addItem(item)
        }
    }

    /// "whisper-master — Working 12s", or "kunai (linux) — Needs you" when the
    /// session is on another machine. The machine only appears when it is not this
    /// one, so the common case stays uncluttered.
    private static func agentMenuTitle(for session: AgentSession, now: Date) -> String {
        let name = session.repo.isEmpty ? "agent" : session.repo
        let where_ = session.isRemote ? " (\(session.machineLabel))" : ""
        return "\(name)\(where_) — \(session.statusLabel(now: now))"
    }

    /// Open one session on the band from the tray. Same door the nudge uses, so
    /// there is one way in and it behaves identically however it was reached.
    @objc private func openAgentSession(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        viewModel.state.agents.focus(sessionID: id)
    }

    private func refreshHistoryMenu() {
        guard let historyMenu, let historyMenuItem else { return }
        let entries = viewModel.state.history
        let currentIDs = entries.map(\.id)

        pasteLastItem?.isEnabled = !entries.isEmpty
        if let first = entries.first {
            pasteLastItem?.title = "Paste Last: \(Self.trimMenuTitle(first.preview))"
        } else {
            pasteLastItem?.title = "Paste Last Transcript"
        }

        // The row for the cancelled words (`AppState.cancelledSlot`) shows no words and goes at 10 minutes.
        let cancelledRow = viewModel.state.cancelledTrayRowTitle
        historyMenuItem.isEnabled = !entries.isEmpty || cancelledRow != nil
        guard currentIDs != renderedHistoryIDs || (cancelledRow != nil) != renderedCancelledRow else { return }
        renderedHistoryIDs = currentIDs
        renderedCancelledRow = cancelledRow != nil

        historyMenu.removeAllItems()

        if let cancelledRow {
            let item = NSMenuItem(title: cancelledRow, action: #selector(copyCancelledDictation), keyEquivalent: "")
            item.target = self
            historyMenu.addItem(item)
            if !entries.isEmpty { historyMenu.addItem(.separator()) }
        }

        if entries.isEmpty {
            if cancelledRow == nil {
                let empty = NSMenuItem(title: "No transcripts yet", action: nil, keyEquivalent: "")
                empty.isEnabled = false
                historyMenu.addItem(empty)
            }
            return
        }

        let display = Array(entries.prefix(10))
        for (index, entry) in display.enumerated() {
            let item = NSMenuItem(
                title: "\(Self.timestampFormatter.string(from: entry.createdAt))  ·  \(Self.trimMenuTitle(entry.preview))",
                action: #selector(pasteHistoryItem(_:)),
                keyEquivalent: index < 9 ? String(index + 1) : ""
            )
            if index < 9 {
                item.keyEquivalentModifierMask = [.command, .shift]
            }
            item.target = self
            item.representedObject = entry.id.uuidString
            item.toolTip = entry.text
            historyMenu.addItem(item)
        }

        historyMenu.addItem(.separator())

        let copyLast = NSMenuItem(
            title: "Copy Last to Clipboard",
            action: #selector(copyLastToClipboard),
            keyEquivalent: "c"
        )
        copyLast.keyEquivalentModifierMask = [.command, .shift]
        copyLast.target = self
        historyMenu.addItem(copyLast)

        let clear = NSMenuItem(
            title: "Clear History",
            action: #selector(clearHistory),
            keyEquivalent: ""
        )
        clear.target = self
        historyMenu.addItem(clear)
    }

    private static func trimMenuTitle(_ text: String, limit: Int = 26) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        let idx = trimmed.index(trimmed.startIndex, offsetBy: limit)
        return String(trimmed[..<idx]) + "…"
    }

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    /// Keep the other-session nudge honest on the same tick everything else runs on.
    ///
    /// Two jobs, and they are opposites. While the band is busy the nudge's clock is
    /// **pinned**, because a window that runs down behind an approval card is a
    /// message the user never received. Once it has had its time on screen it is
    /// **dropped**, so a stale pointer cannot reappear the next time the band frees
    /// up. Same paused-clock shape the due reminder uses.
    private func reconcileAgentNudge() {
        let state = viewModel.state
        guard state.agents.nudge != nil else { return }
        guard state.canShowAgentNudge else {
            state.agents.holdNudge()
            return
        }
        guard let raisedAt = state.agents.nudgeAt else { return }
        if Date().timeIntervalSince(raisedAt) >= AgentSurfaceController.nudgeHold {
            state.agents.dismissNudge()
        }
    }

    /// The Ready notice's paused clock, in the shape of `reconcileAgentNudge`.
    /// While dictation, a higher band or setup holds the notch, the clock is held
    /// (one write, when the hold ends); after its time on screen it is dropped,
    /// so it cannot come back stale.
    private func reconcileReadyNotice() {
        let state = viewModel.state
        guard state.readyNoticeAt != nil else { return }
        guard onboardingWindow == nil, state.canShowReadyNotice else {
            viewModel.holdReadyNotice()
            return
        }
        viewModel.resumeReadyNotice()
        guard let shownAt = state.readyNoticeAt else { return }
        if Date().timeIntervalSince(shownAt) >= AppState.readyNoticeDuration {
            viewModel.dropReadyNotice()
        }
    }

    private func trayAppearance(for state: AppState) -> (String?, String, String) {
        if state.preparingEngine != nil {
            let percent = Int((state.download?.fractionCompleted ?? 0) * 100)
            let label = "Setting up voice engine — \(percent)%"
            return ("arrow.down.circle", label, label)
        }
        switch state.phase {
        case .recording:
            return ("waveform.circle.fill", "Typing.sucks — recording", "Recording…")
        case .stopping:
            return ("waveform.circle", "Typing.sucks — finalizing", "Finalizing…")
        case .preparingModels:
            return ("arrow.down.circle", "Typing.sucks — preparing", "Preparing…")
        case .failed:
            return ("exclamationmark.triangle.fill", "Typing.sucks — error", "Error")
        case .idle:
            // A capture session is the one state the tray must never hide: the mic may be
            // open with no window up. It outranks the install and agent states below.
            if state.meetings.holdsCapture {
                let now = Date()
                let minutes = NotchCaptureMarks.minutes(
                    since: state.meetings.captureStartedAt ?? now, now: now)
                return (
                    "record.circle.fill", "Typing.sucks — recording meeting notes",
                    NotchCaptureMarks.headline(minutes: minutes))
            }
            if !state.selectedEngine.isInstalled {
                return ("arrow.down.circle", "Typing.sucks — voice engine not installed", "Voice engine not installed")
            }
            // **The one agent state the menu bar reflects.** An agent blocked on a
            // permission you cannot see is the failure this whole feature exists to
            // prevent, and the tray is the surface that is always there — no
            // shortcut, no band, no timing. Everything else about the agents stays
            // in the notch, because a menu-bar icon that changed on every tool call
            // would be noise.
            if state.agents.otherSessionNeedsYou {
                return (
                    "hand.raised.fill", "Typing.sucks — an agent needs you",
                    "An agent needs you")
            }
            if state.agents.runningSessionCount > 0 {
                let count = state.agents.runningSessionCount
                let label = count == 1 ? "1 agent working" : "\(count) agents working"
                return (nil, "Typing.sucks — \(label)", label)
            }
            return (nil, "Typing.sucks — ready", "Ready")
        }
    }

    private func setupWindow() {
        let rootView = SettingsView(
            viewModel: viewModel,
            state: viewModel.state,
            reopenOnboarding: { [weak self] in self?.showOnboarding() },
            checkForUpdates: { [weak self] in self?.updaterController.checkForUpdates(nil) },
            startSetup: { [weak self] in self?.viewModel.prepareSelectedEngineInBackground() },
            cancelSetup: { [weak self] in self?.viewModel.cancelModelPreparation() },
            signOut: { [weak self] in self?.signOut() },
            signIn: { [weak self] in self?.presentAuthGate() },
            startDictation: { [weak self] in self?.startRecording() }
        )
        // Inject the shared Clerk instance so the Account panel can read the
        // signed-in user reactively (same source the auth gate observes).
        let host = NSHostingController(rootView: rootView.environment(Clerk.shared))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Typing.sucks"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        // Appearance is pinned app-wide to `.aqua` in
        // `applicationDidFinishLaunching`, so the window inherits light without
        // pinning it here.
        window.backgroundColor = Theme.canvasNSColor
        window.contentViewController = host
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        // No frame autosave: the window opens at a consistent default size every
        // time (applied in showWindow), rather than restoring a prior resize.
        self.window = window
    }

    /// Size the settings window to 80% of the screen's usable width and its full
    /// usable height, centered horizontally — applied on every open.
    private func applyDefaultWindowFrame(_ window: NSWindow) {
        guard let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let width = visible.width * 0.8
        let height = visible.height
        let origin = NSPoint(x: visible.minX + (visible.width - width) / 2, y: visible.minY)
        window.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
    }

    private func setupPill() {
        pillWindow = DictationPillWindow(
            state: viewModel.state,
            onOpenNotes: { [weak self] in
                // Tapping the "reminder set · tap to change" banner opens Settings →
                // Notes & Reminders; the requested section is consumed by SettingsView.
                guard let self else { return }
                // Notes are the account's. Signed out, the one band that leads here
                // is the sign-in prompt, so a tap opens sign-in.
                guard self.isSignedIn else {
                    self.presentAuthGate()
                    return
                }
                self.viewModel.state.requestedSettingsSection = .notes
                self.showWindow()
            },
            onOpenSystemSettings: { [weak self] target in
                // "Microphone access is off" and "No sound from …": the pane that
                // fixes it. Opens a pane only; no device or permission is changed.
                switch target {
                case .microphoneSettings: self?.permissionsManager.openMicrophoneSettings()
                case .soundSettings: self?.permissionsManager.openSoundSettings()
                case .notes, .none: break
                }
            },
            onOpenAccessibility: { [weak self] in
                self?.permissionsManager.openAccessibilitySettings()
            },
            onCopyUndelivered: { [weak self] in
                // The Copy button on the "nowhere to type that" hint — hands over
                // the polished transcript when the on-device pass produced one.
                self?.viewModel.copyUndeliveredTranscript()
            },
            onCopyAnswer: { [weak self] in
                self?.viewModel.copyAnswer()
            },
            onDraft: { [weak self] action in
                self?.viewModel.handleDraftAction(action)
            },
            onToggleDueReminder: { [weak self] in
                // The checkbox on a reminder that just came due — ticks it off, or
                // puts it back if the tick was a misfire.
                self?.toggleDueReminder()
            },
            onCompleteNowReminder: { [weak self] id in
                // The checkbox on the ambient row: a reminder that is merely late,
                // not one that just fired. `refreshNow` follows the write because
                // the row is re-ranked on a one-minute tick, and waiting up to a
                // minute for it to leave reads as the tap having done nothing.
                guard let self else { return }
                self.viewModel.state.notesStore.completeReminder(id)
                self.viewModel.state.now.refreshNow()
            },
            onJoin: { [weak self] url in
                self?.openConferenceLink(url)
            },
            onCancelCapture: { [weak self] in
                self?.viewModel.cancelCapture(source: .bar)
            },
            onKeepCancelled: { [weak self] in
                self?.viewModel.keepCancelledText()
            })
        pillWindow?.show()

        // Resting the pointer on the notch opens the quick-actions band (reminders
        // + notes at a glance). It is not started here: it opens only for a signed-in
        // account (`revealAccountSurfaces`), because the stores it shows are empty
        // before that and "New note" would write to a file nothing loads. It also
        // stays shut whenever the dictation surface has something of its own to
        // say — see `AppState.notchIsOccupied`.
        quickActionsWindow = NotchQuickActionsWindow(
            state: viewModel.state,
            onJoin: { [weak self] url in
                self?.openConferenceLink(url)
            },
            onOpenLink: { [weak self] url in
                self?.openNotchLink(url)
            },
            onOpenNotes: { [weak self] request in
                guard let self else { return }
                self.viewModel.state.requestedSettingsSection = .notes
                // A composer can't live on the bezel panel (no key window, no text
                // field), so "New note" / "New reminder" open the real editor.
                self.viewModel.state.requestedNotesComposer = request
                self.showWindow()
            },
            onOpenSettings: { [weak self] section in
                guard let self else { return }
                self.viewModel.state.requestedSettingsSection = section
                self.showWindow()
            })

        // Watch for a Bluetooth mic input so the notch can offer to switch to
        // the built-in mic (keeps earphones in hi-fi). Read-only detection.
        bluetoothInputMonitor = BluetoothInputMonitor(state: viewModel.state)
        bluetoothInputMonitor?.start()
    }

    /// Keep the one `FnKeyTap` alive while Accessibility is granted, for any push-to-talk key: it
    /// consumes Esc for a cancel (`EscapeCancel`). It holds the Globe key only while fn is the
    /// push-to-talk key or the coding-agent key, and not otherwise.
    ///
    /// Without it the monitors only observe `flagsChanged`, so macOS acts on the
    /// Globe key too (emoji picker, input-source switch, Apple's dictation), and the
    /// hands-free double-tap opens and shuts the picker, stealing focus from the app
    /// the dictation is aimed at. This writes no system setting.
    ///
    /// Change-guarded on `(wantsFn, AXIsProcessTrusted(), hold-to-talk)` like the rest of the 0.5 s
    /// path. Only this function creates the tap, so `swift test` and the snapshot
    /// renderer, which never run the tick, never create one.
    private func reconcileFnKeyTap() {
        let state = viewModel.state
        let wantsFn = state.hotkey == .fn || state.effectiveAgentHotkey == .fn
        // Esc cancel arms only on a held key, so toggle mode needs no tap unless fn is the key.
        let wantsTap = wantsFn || state.holdToTalkEnabled
        let trusted = permissionsManager.accessibilityGranted()
        let key = (wantsFn ? 1 : 0) | (trusted ? 2 : 0) | (wantsTap ? 4 : 0)
        let uptime = ProcessInfo.processInfo.systemUptime
        let retry = key == appliedFnTapKey && fnKeyTap == nil && trusted && wantsTap && uptime >= fnTapRetryAt
        if key != appliedFnTapKey || retry {
            appliedFnTapKey = key
            fnKeyTap?.stop()
            fnKeyTap = nil
            // The status is about the Globe key, so a tap that runs for Esc alone reads notNeeded.
            if !trusted {
                viewModel.setFnKeyTapStatus(wantsFn ? .needsAccessibility : .notNeeded)
            } else if !wantsTap {
                viewModel.setFnKeyTapStatus(.notNeeded)
            } else if let tap = FnKeyTap.start(
                ownsFn: wantsFn,
                onFlags: { [weak self] keyCode, flags, now, stamp in
                    self?.feedFlags(keyCode: keyCode, flags: flags, now: now, stamp: stamp)
                },
                onResumed: { [weak self] in self?.resyncFnState() },
                onEscape: { [weak self] in self?.viewModel.cancelCapture(source: .escape) }
            ) {
                fnKeyTap = tap
                viewModel.setFnKeyTapStatus(wantsFn ? .live : .notNeeded)
                Log.app.info("the key tap is live (Globe key owned: \(wantsFn, privacy: .public))")
            } else {
                viewModel.setFnKeyTapStatus(wantsFn ? .failed : .notNeeded)
                fnTapRetryAt = uptime + 5
                // Once per setting: a stale grant retries every 5 s, and each retry would log.
                if !retry { Log.app.error("macOS refused the key tap although Accessibility is on") }
            }
        }
        syncEscapeCancel()
        // A release the tap never delivered (it was off, or the callback was cut)
        // would leave a hold-to-talk recording open, so while one runs, check the
        // keyboard itself. A no-op when fn is down, or when the handlers already
        // saw the release.
        if wantsFn, fnKeyTap != nil, state.phase == .recording { resyncFnState() }
    }

    /// Hand the tap the Esc rule's inputs (`EscapeCancel.armed`). It runs on each `phase` or latch change
    /// (`AppState.captureInputsChanged`), on each push-to-talk event and on the 0.5 s tick. The tap also
    /// needs the key's bit in the Esc event itself, so a flag that lags a release consumes nothing.
    private func syncEscapeCancel() {
        guard let fnKeyTap else { return }
        let state = viewModel.state
        fnKeyTap.setEscapeCancel(
            armed: EscapeCancel.armed(
                phase: state.phase, keyDown: hotkeyManager?.isKeyDown ?? false,
                handsFree: state.handsFreeActive, holdToTalk: state.holdToTalkEnabled),
            modifierBit: state.hotkey.modifierBit)
    }

    /// The tap's events and the resync both end here: every consumer of modifier keys.
    private func feedFlags(keyCode: UInt16, flags: UInt, now: TimeInterval, stamp: UInt64?) {
        hotkeyManager?.handleFlags(keyCode: keyCode, flags: flags, now: now, stamp: stamp)
        agentHotkeyManager?.handleFlags(keyCode: keyCode, flags: flags, now: now, stamp: stamp)
        commandChordMonitor?.handleFlags(keyCode: keyCode, flags: flags, now: now, stamp: stamp)
    }

    /// Reads the keyboard's own modifier state and, if fn is up, feeds a release (no
    /// stamp) to the three consumers. Their edge guards make it a no-op when they
    /// already saw one.
    private func resyncFnState() {
        guard !CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn) else { return }
        feedFlags(
            keyCode: HotkeyManager.HotkeyOption.fn.keyCode, flags: 0,
            now: ProcessInfo.processInfo.systemUptime, stamp: nil)
    }

    /// A monitor delivered an fn event after the tap went live. With the tap in front
    /// that cannot happen, so the tap is not holding the key (another app's tap is in
    /// front of ours, or a stale Accessibility grant gives a tap that hears nothing).
    private func fnMonitorSawFn(at timestamp: TimeInterval) {
        guard let fnKeyTap, viewModel.state.fnKeyTapStatus == .live, timestamp > fnKeyTap.startedAt else { return }
        viewModel.setFnKeyTapStatus(.failed)
        Log.app.error("an NSEvent monitor saw the fn key while the Globe key tap was live; the tap is not in front")
    }

    private func setupHotkey() {
        hotkeyManager = HotkeyManager(
            hotkey: viewModel.state.hotkey,
            // Hold to dictate; double-tap to keep dictating hands-free.
            latchesOnDoubleTap: true,
            holdToTalk: { [weak self] in self?.viewModel.state.holdToTalkEnabled ?? true }
        ) { [weak self] event in
            guard let self else { return }
            // The key's state moved, so the Esc rule's flag does too (`syncEscapeCancel`).
            defer { self.syncEscapeCancel() }
            switch event {
            case .start:
                // Dictation needs no account (owner decision D2, 2026-11-27), so a
                // press records signed in or not. Setup can still hold it.
                guard self.ensureCanDictate(), self.onboardingAllowsCapture() else { return }
                self.viewModel.handleHotkeyStart()
            case .stop:
                self.viewModel.handleHotkeyStop()
            case .handsFree:
                // Gated like `.start`: an ignored press on an early beat must not
                // latch hands-free either.
                guard self.ensureCanDictate(), self.onboardingAllowsCapture() else { return }
                self.viewModel.handleHotkeyHandsFree()
            case .toggle:
                guard self.ensureCanDictate(), self.onboardingAllowsCapture() else { return }
                self.viewModel.handleHotkeyToggle()
            }
        }
        viewModel.captureInputsChanged = { [weak self] in self?.syncEscapeCancel() }
        viewModel.hotkeyGestureReset = { [weak self] in
            self?.hotkeyManager?.resetGesture()
        }
        // The Coding page is open, the app is in front and its window is on screen: a typed Crew task that
        // ends needs no notch card. Not `isKeyWindow`, because a notch panel can hold key focus.
        viewModel.crewConsoleWatching = { [weak self] in
            guard let self, let window = self.window else { return false }
            return self.viewModel.state.crewConsoleOpen && window.isVisible && NSApp.isActive
                && window.occlusionState.contains(.visible)
        }

        // **The assistant chord: hold fn + control.** This is the single way in to
        // every agent action and connector conversation — file a note or a reminder,
        // read the calendar, run a connector write, or just ask a question — and the
        // transcript is handled instead of typed. A chord rather than a key of its
        // own, because with the default fn push-to-talk it reads as "dictate, plus
        // control" — and it can therefore arm a recording that fn has *already*
        // started (the two presses are never simultaneous), which is why the view
        // model handles the edges rather than this closure. Behind sign-in, unlike
        // dictation (`AccountFeature.assistant`): signed out, the press says so on
        // the notch and the words are held, never typed.
        //
        // ⚠️ It is installed **here**, unconditionally, and must stay that way. It
        // spent a release nested inside `reconcileAgentHotkey()` below, downstream of
        // that function's two early returns — and since the coding-agent key is off by
        // default, the guard fired on every fresh install and the chord was never
        // created at all. fn + control simply dictated. The assistant does not depend
        // on the agent key, so nothing about its installation may.
        commandChordMonitor = ModifierChordMonitor(chord: .command) { [weak self] event in
            guard let self else { return }
            switch event {
            case .engaged:
                guard self.ensureCanUseAssistant() else {
                    // Setup owns the key until it ends, as it does for dictation.
                    if self.onboardingWindow == nil {
                        self.viewModel.refuseForSignIn("Sign in to use the assistant")
                    }
                    return
                }
                guard self.onboardingAllowsCapture() else { return }
                self.viewModel.handleCommandChordEngaged()
            case .released:
                self.viewModel.handleCommandChordReleased()
            }
        }
        commandChordMonitor?.onMonitorSawFn = { [weak self] timestamp in
            self?.fnMonitorSawFn(at: timestamp)
        }

        // The agent key is optional and user-chosen, so it is installed by the same
        // reconcile the refresh loop runs rather than once here.
        reconcileAgentHotkey()

        // Esc dismisses whatever agent band is up — the reply, the glance, the
        // working row. Observation, not consumption: a global monitor cannot
        // swallow the key, and does not need to; the band closing is the whole
        // effect. (The one tap, `FnKeyTap`, consumes fn, and Esc only while the push-to-talk key is
        // held in a recording; a consumed Esc never reaches these monitors.) The turn itself keeps running server-side (the stop button on
        // the working row is what interrupts).
        //
        // The assistant is asked first (`handleAssistantEscape`): it denies a waiting
        // approval card, stops a running loop, drops a staged draft, or closes a long
        // answer. Because the key is only observed, an Esc meant for another app does
        // this too; each is safe to do by mistake (a denial, words filed as a note,
        // nothing typed, a band closed).
        escKeyMonitorGlobal = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            self?.handleEscIfAgentSurfaceShowing(event)
        }
        escKeyMonitorLocal = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            self?.handleEscIfAgentSurfaceShowing(event)
            return event
        }
    }

    private func handleEscIfAgentSurfaceShowing(_ event: NSEvent) {
        guard event.keyCode == 53 else { return }
        if viewModel.handleAssistantEscape() { return }
        let state = viewModel.state
        guard state.shouldShowAgentReply || state.shouldShowAgentGlance
            || state.shouldShowAgentWorking
        else { return }
        state.agents.closeGlance()
    }

    /// Install, move or remove the coding-agent key to match the preference.
    ///
    /// Change-guarded like everything else on the 0.5s path: this runs twice a second
    /// for the life of the process and the answer is identical on nearly every tick.
    ///
    /// A key that collides with push-to-talk resolves to `nil` (see
    /// `AppState.effectiveAgentHotkey`) and the monitor comes down, rather than two
    /// monitors fighting over one physical key — dictation wins, because it is the
    /// thing the app is for.
    private func reconcileAgentHotkey() {
        let wanted = viewModel.state.effectiveAgentHotkey
        guard wanted != installedAgentHotkey else { return }
        installedAgentHotkey = wanted

        guard let wanted else {
            agentHotkeyManager = nil
            return
        }
        if let agentHotkeyManager {
            agentHotkeyManager.setHotkey(wanted)
            return
        }
        agentHotkeyManager = HotkeyManager(
            hotkey: wanted,
            // No hands-free latch: a held key that keeps listening after release is
            // right for typing a paragraph, and wrong for a key whose release is what
            // sends the words somewhere.
            latchesOnDoubleTap: false,
            holdToTalk: { true }
        ) { [weak self] event in
            guard let self else { return }
            switch event {
            case .start:
                guard self.ensureCanUseAssistant() else {
                    if self.onboardingWindow == nil {
                        self.viewModel.refuseForSignIn("Sign in to talk to coding agents")
                    }
                    return
                }
                guard self.onboardingAllowsCapture() else { return }
                self.viewModel.handleAgentKeyStart()
            case .stop:
                self.viewModel.handleAgentKeyStop()
            case .handsFree, .toggle:
                break
            }
        }
    }

    /// Present first-run setup **in the notch** (`NotchOnboardingWindow`), so the
    /// permissions are granted on the same surface dictation will use.
    ///
    /// The dictation pill is hidden while it's up: both panels anchor to the notch
    /// and the engine download that starts at launch would otherwise draw its
    /// progress band straight through the onboarding one.
    ///
    /// Every path in plays the opening (the stage): the launch, and the menu and
    /// About replays too, so an existing user sees it when they ask for setup.
    private func showOnboarding(userID: String? = nil) {
        // During a sign-out the account's surfaces are already down, so a window
        // made now would outlive the hide that should release it.
        guard !signOutHold.inFlight else { return }
        if let onboardingWindow {
            onboardingWindow.show()
            return
        }

        // Whoever we present to, record the whole current flow as seen once they
        // finish or dismiss — so it opens once per account and only future new
        // steps reappear. Resolve the id now (menu reopens pass none).
        let seenUserID = userID ?? currentOnboardingUserID()
        let markSeen: () -> Void = {
            if let seenUserID {
                OnboardingProgress.markSeen(OnboardingStep.allCases.map(\.id), userID: seenUserID)
            }
        }

        pillWindow?.hide()
        // Onboarding owns the notch for the duration; the hover band must not open
        // through it (both anchor to the same strip).
        quickActionsWindow?.suspend()

        onboardingWindow = NotchOnboardingWindow(
            state: viewModel.state,
            permissions: permissionsManager,
            onOpenSettings: { [weak self] in self?.showWindow() },
            // × or ⌘W: drop to the tray. Marked seen so it doesn't reopen every
            // launch; the "Reopen Onboarding…" menu item still can.
            onClose: { [weak self] in self?.endOnboarding(nil, markSeen: markSeen) },
            onComplete: { [weak self] kind in self?.endOnboarding(kind, markSeen: markSeen) },
            // Ready's Failed variant: Try Again starts one more prep now.
            onRetryEngine: { [weak self] in self?.viewModel.prepareDefaultEngineOnLaunch() },
            settingsVisible: { [weak self] in self?.window?.isVisible == true }
        )
        onboardingWindow?.show()
    }

    /// The finish plan, for every way setup ends: a finish kind, or nil for ×
    /// and ⌘W. The window has already given focus back (`willEnd`). No kind asks
    /// for notifications: the next launch does.
    private func endOnboarding(_ kind: OnboardingFinish?, markSeen: () -> Void) {
        markSeen()
        dismissOnboarding()
        // Idempotent: a model already on disk just loads, and after a failure
        // this is the one more background attempt the Failed copy promises.
        viewModel.prepareDefaultEngineOnLaunch()
        let state = viewModel.state
        if state.preparedEngine != state.selectedEngine { viewModel.armReadyNotice() }
        guard let kind else { return }
        Analytics.shared.send(.onboardingFinished)
        // Done and the capture-key hand-off give focus back to the app the user
        // came from; only Close and open Settings opens it, never behind the gate.
        // The hold is false here on every path today (a sign-out's hide stops the
        // outro's completion, and the hand-off needs `isSignedIn`); it stays as
        // the guard for a completion that ever runs during a sign-out.
        if OnboardingFinishPlan.plan(for: kind, signOutInFlight: signOutHold.inFlight).opensSettings {
            showWindow()
        }
    }

    /// Tear the onboarding band down and give the notch back to the dictation
    /// pill.
    private func dismissOnboarding() {
        onboardingWindow?.close()
        onboardingWindow = nil
        pillWindow?.show()
        quickActionsWindow?.resume()
    }

    @objc
    private func showWindow() {
        // Settings opens signed in or not. Signed out, the pages made of an
        // account say so (`SignInRequiredView`). During a sign-out the account's
        // surfaces are down, so it waits for the hold to end.
        guard !signOutHold.inFlight else { return }
        // Re-sync Login Items in case the user flipped it in System Settings.
        LaunchAtLogin.shared.refresh()
        NSApp.activate(ignoringOtherApps: true)
        if let window { applyDefaultWindowFrame(window) }
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }

    /// The tray's Sign In… (and the sign-in buttons in Settings, through
    /// `presentAuthGate`).
    @objc
    private func signIn() {
        presentAuthGate()
    }

    @objc
    private func showOnboardingFromMenu() {
        // The user chose the tray item, so the app comes forward and the band
        // can take the keyboard. Setup never activates the app on its own.
        NSApp.activate(ignoringOtherApps: true)
        showOnboarding()
    }

    @objc
    private func checkForUpdates(_ sender: Any?) {
        // Bring the app forward so Sparkle's update window/alert appears on top
        // rather than behind whatever the user was working in.
        NSApp.activate(ignoringOtherApps: true)
        updaterController.checkForUpdates(sender)
    }

    @objc
    private func startRecording() {
        guard ensureCanDictate(), onboardingAllowsCapture() else { return }
        viewModel.startRecording()
    }

    @objc
    private func toggleEndpointPause() {
        viewModel.setAgentEndpointPaused(!viewModel.state.agentEndpoint.paused)
    }

    @objc
    private func toggleConnectedToolPause() {
        viewModel.setConnectedToolPaused(!viewModel.state.connectedTool.paused)
    }

    @objc
    private func toggleMeetingNotes() {
        let meetings = viewModel.state.meetings
        if meetings.isRecording {
            meetings.stopNotes()
        } else {
            startMeetingNotes()
        }
    }

    /// Every start of meeting notes: the tray item, and `MeetingController.requestNotes`
    /// for the live window's Start, the notch offer, the Meetings page and Today.
    /// A capture like the tray's Start Dictation, but the notes land in the
    /// account's store, so it is behind an account (`AccountFeature.assistant`).
    private func startMeetingNotes() {
        guard ensureCanUseAssistant() else {
            viewModel.showSignInPrompt("Sign in to take meeting notes")
            return
        }
        guard onboardingAllowsCapture() else { return }
        viewModel.state.meetings.takeNotes()
    }

    @objc
    private func stopRecording() {
        viewModel.requestEnd()
    }

    @objc
    private func cancelVoiceEngineSetup() {
        viewModel.cancelModelPreparation()
    }

    @objc
    private func pasteLast() {
        viewModel.pasteLastTranscript()
    }

    @objc
    private func pasteHistoryItem(_ sender: NSMenuItem) {
        guard let idString = sender.representedObject as? String,
              let id = UUID(uuidString: idString),
              let entry = viewModel.state.history.first(where: { $0.id == id }) else { return }
        viewModel.pasteText(entry.text)
    }

    @objc
    private func copyLastToClipboard() {
        guard let first = viewModel.state.history.first else { return }
        viewModel.copyToClipboard(first.text)
    }

    @objc
    private func copyCancelledDictation() {
        viewModel.copyCancelledWords()
    }

    @objc
    private func clearHistory() {
        viewModel.clearAllHistory()
        refreshHistoryMenu()
    }

    @objc
    private func quitApp() {
        // Teardown lives in `applicationWillTerminate`: the quit gate may be cancelled.
        NSApp.terminate(nil)
    }
}

extension AppDelegate: SPUUpdaterDelegate {
    /// Admit beta appcast items for a user carrying the Clerk `betaAccess` flag.
    /// Sparkle calls this on the main thread before every check, so it tracks the
    /// *current* Clerk session: a flag flipped server-side moves the user between
    /// the tracks on the next check, with no relaunch and no reinstall.
    ///
    /// ⚠️ This replaced a `feedURLString(for:)` override that pointed beta users
    /// at a second appcast. That could never work: the beta feed served a
    /// re-badged `…mac.beta` bundle, and Sparkle rejects an archive whose bundle
    /// neither matches the host's file name nor its bundle id, so the update was
    /// offered, downloaded, and then refused. One feed plus a channel tag is the
    /// mechanism Sparkle actually provides for this. There is no feed override
    /// now — `SUFeedURL` in Info.plist is correct for stable and beta alike, and
    /// `Scripts/channel.sh` bakes the dev feed into the dev bundle.
    nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        MainActor.assumeIsolated { BetaAccess.allowedChannels }
    }

    /// Light the sidebar's update card. Sparkle calls this for **every** kind of
    /// check — the silent `checkForUpdateInformation()` below, the scheduled
    /// background check, and a manual one — so the card appears without any
    /// window being thrown at the user, which is the whole point of it.
    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        MainActor.assumeIsolated {
            viewModel.state.availableUpdateVersion = item.displayVersionString
        }
    }

    /// Put the card away again when the feed says this build is current — the
    /// user updated from somewhere else, or the release was pulled.
    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        MainActor.assumeIsolated { viewModel.state.availableUpdateVersion = nil }
    }
}

extension AppDelegate: SPUStandardUserDriverDelegate {
    /// Opt into gentle reminders: Sparkle defers its window for scheduled
    /// updates and leaves it to us to remind the user — which we do with a
    /// notification (below), so they see an update without opening the app.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        if state.userInitiated {
            // Manual check: bring Sparkle's update window to the front.
            NSApp.activate(ignoringOtherApps: true)
        } else {
            // Scheduled check: post the gentle reminder. We don't gate on
            // background — as a regular Dock app the user usually HAS us active,
            // and `willPresent` makes the banner show in the foreground too.
            // Tapping it triggers the update (`didReceive`).
            postUpdateAvailableNotification(for: update)
        }
    }

    /// Clear the delivered reminder once the user engages with the update, so a
    /// stale notification doesn't linger (and the reused identifier can re-alert).
    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        UNUserNotificationCenter.current()
            .removeDeliveredNotifications(withIdentifiers: [Self.updateNotificationIdentifier])
    }

    private func postUpdateAvailableNotification(for update: SUAppcastItem) {
        let content = UNMutableNotificationContent()
        content.title = "Update available"
        content.body = "Typing.sucks \(update.displayVersionString) is ready to install."
        let request = UNNotificationRequest(
            identifier: Self.updateNotificationIdentifier,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Reminders

    /// Alert any reminders that have come due (called each refresh tick). Marks
    /// each fired so it alerts once; each style takes over its own surface — the
    /// notch band or the alarm window — one at a time, and a reminder that can't
    /// have that busy surface stays due and re-fires when it frees up.
    private func fireDueReminders() {
        let store = viewModel.state.notesStore
        for reminder in store.dueReminders(asOf: Date()) {
            switch reminder.alertStyle {
            case .notification:
                // The notch is where everything else this app says lands, so a
                // reminder announces itself there too rather than in Notification
                // Centre. Same busy rule as the alarm: only mark it fired once the
                // band has actually taken it.
                //
                // Order matters: the band keeps `reminder` as the pre-`markFired`
                // snapshot, which is what un-ticking its checkbox restores.
                if presentReminderInNotch(reminder) {
                    store.markFired(reminder.id)
                }
            case .alarm:
                // The alarm rings until the user acts: Snooze pushes it out, Done
                // completes it (or re-arms a repeat). We deliberately DON'T
                // `markFired` here — the busy guard (`present` returns false while
                // an alarm is up) stops re-fires, and the user's action is what
                // clears the due state. Marking fired too would double-advance a
                // repeating reminder (once on fire, again on Done).
                let id = reminder.id
                alarmController.present(
                    reminder,
                    onSnooze: { [weak self] in self?.viewModel.state.notesStore.snoozeReminder(id, by: 5 * 60) },
                    onDone: { [weak self] in self?.viewModel.state.notesStore.completeReminder(id) }
                )
            }
        }
    }

    /// Drop a due reminder into the notch, with its chosen sound. Returns false
    /// when the band can't take it right now — one announcement at a time, and it
    /// yields to the surfaces `AppState.canShowDueReminderBanner` names — in which
    /// case the caller leaves the reminder due so it re-fires on a later tick.
    @discardableResult
    private func presentReminderInNotch(_ reminder: ReminderItem) -> Bool {
        let state = viewModel.state
        guard state.dueReminder == nil, state.canShowDueReminderBanner else { return false }
        state.dueReminder = reminder
        state.dueReminderAt = Date()
        state.dueReminderCompleted = false
        Feedback.reminderDue(soundName: reminder.soundName)
        return true
    }

    /// The due-reminder banner's checkbox, both ways.
    ///
    /// Ticking goes through `completeReminder`, so a repeating reminder rolls to
    /// its next occurrence rather than being retired. Un-ticking hands back the
    /// Open a meeting's conference link.
    ///
    /// Re-checked against `ConferenceLink.isJoinable` at the point of opening, not
    /// only where it was extracted. The URL travels from an event body through a
    /// value type and a SwiftUI closure to get here, and `NSWorkspace.open` will
    /// happily launch a `file://` or a custom scheme — so the allowlist is applied
    /// again at the one call that acts on it. A link that fails the check is
    /// dropped silently: the button is only ever drawn for one that passed, so a
    /// failure here means something upstream is wrong rather than that the user
    /// needs telling.
    /// A pinned connector's item or home, from the notch band. Re-checked here for
    /// the same reason `openConferenceLink` is: the link came out of a third party's
    /// API response, and `NSWorkspace.open` will launch whatever it is handed.
    private func openNotchLink(_ url: URL) {
        guard NotchConnectorLinks.isOpenable(url) else {
            Log.app.error("Refused to open a non-https link from the notch")
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func openConferenceLink(_ url: URL) {
        guard ConferenceLink.isJoinable(url) else {
            Log.app.error("Refused to open a non-conference link from the notch")
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// snapshot the band has been holding since it fired — the only copy of the
    /// occurrence a repeat's roll-forward moved past.
    private func toggleDueReminder() {
        let state = viewModel.state
        guard let reminder = state.dueReminder else { return }
        if state.dueReminderCompleted {
            state.notesStore.restoreReminder(reminder)
            state.dueReminderCompleted = false
        } else {
            state.notesStore.completeReminder(reminder.id)
            state.dueReminderCompleted = true
        }
        // Restart the hold from the answer, so the undo window is measured from the
        // tick rather than from whatever was left of the announcement.
        state.dueReminderAt = Date()
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    /// Sparkle's gentle update reminder is the **only** thing this app posts to
    /// Notification Centre. Reminders coming due are announced in the notch
    /// (`presentReminderInNotch`) or by the alarm window.
    static let updateNotificationIdentifier = "app.whispermaster.update-available"

    /// Show the update banner even when the app is frontmost (otherwise macOS
    /// suppresses notifications for the active app).
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    /// Tapping the update reminder kicks off the update flow.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let identifier = response.notification.request.identifier
        if identifier == Self.updateNotificationIdentifier,
           response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            NSApp.activate(ignoringOtherApps: true)
            updaterController.checkForUpdates(nil)
        }
        completionHandler()
    }
}
