import AppKit

/// What macOS itself does when the Globe/**fn** key is pressed, and the undo for the
/// one change that older builds made to it.
///
/// The Globe key's system action (emoji picker, input-source switch, Apple's own
/// dictation) is stopped by `FnKeyTap`, an event tap that swallows the key while it
/// is ours. **The app writes no system setting any more.** Builds before the tap set
/// `AppleFnUsageType` to 0 in `NSGlobalDomain` once, and recorded that they had
/// (below). This file reads the key and undoes only that recorded write.
///
/// The preference is read through `CFPreferences` against
/// `kCFPreferencesAnyApplication` (the global domain our old builds wrote), not
/// `UserDefaults.standard`, whose writes land in our own app domain.
enum FnKeyBehavior: Int {
    case doNothing = 0
    case changeInputSource = 1
    case showEmoji = 2
    case startDictation = 3

    private static let defaultsKey = "AppleFnUsageType" as CFString

    /// The global value, or nil when the key is absent (macOS then applies its own
    /// default, which is *not* "do nothing" on a Mac with a Globe key).
    static var current: FnKeyBehavior? {
        let value = CFPreferencesCopyValue(
            defaultsKey,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost)
        guard let raw = value as? Int else { return nil }
        return FnKeyBehavior(rawValue: raw)
    }

    // MARK: - Undoing an old claim

    /// Records that an older build set the key to 0, and what it was before. Two keys
    /// rather than one so a person who set the pref back by hand is not overruled.
    /// Nothing writes these any more; they are only read and then cleared.
    private static let claimedKey = "WhisperMaster.fnUsage.claimed.v1"
    private static let previousKey = "WhisperMaster.fnUsage.previous.v1"

    /// What the system did with the Globe key before an older build claimed it, if one did.
    static var claimedPreviousBehavior: FnKeyBehavior? {
        guard UserDefaults.standard.bool(forKey: claimedKey) else { return nil }
        return FnKeyBehavior(rawValue: UserDefaults.standard.integer(forKey: previousKey))
    }

    /// What `restoreSystemFnBehavior()` does to the system key, as a pure decision.
    enum RestoreStep: Equatable {
        /// No recorded claim: the value, if any, is not ours to touch.
        case nothing
        /// A claim is recorded but the global value is no longer 0, so a person or
        /// another tool has set it since. Drop our record, leave the value.
        case clearClaimOnly
        /// The key was absent before we wrote 0. Delete it.
        case deleteKey
        /// The key held this value before we wrote 0. Put it back.
        case write(FnKeyBehavior)
    }

    static func restoreStep(claimed: Bool, previous: FnKeyBehavior, current: FnKeyBehavior?) -> RestoreStep {
        guard claimed else { return .nothing }
        guard current == .doNothing else { return .clearClaimOnly }
        return previous == .showEmoji ? .deleteKey : .write(previous)
    }

    /// Undo the one write our older builds made, and only that write: it acts only
    /// when the claim is recorded and the global value is still 0. A claim recorded
    /// when the key was absent (or was the emoji picker, macOS's default) deletes the
    /// key; any other recorded value is written back. Both claim records are cleared.
    ///
    /// Not verified on hardware yet: whether a running HIToolbox picks the change up
    /// before the next login.
    @discardableResult
    static func restoreSystemFnBehavior() -> RestoreStep {
        let step = restoreStep(
            claimed: UserDefaults.standard.bool(forKey: claimedKey),
            previous: claimedPreviousBehavior ?? .showEmoji,
            current: current)
        switch step {
        case .deleteKey: setGlobal(nil)
        case let .write(behavior): setGlobal(behavior.rawValue as CFNumber)
        case .nothing, .clearClaimOnly: break
        }
        if step != .nothing {
            UserDefaults.standard.removeObject(forKey: claimedKey)
            UserDefaults.standard.removeObject(forKey: previousKey)
        }
        return step
    }

    /// Sets the global value, or deletes the key when `value` is nil.
    private static func setGlobal(_ value: CFPropertyList?) {
        CFPreferencesSetValue(
            defaultsKey,
            value,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost)
        CFPreferencesSynchronize(
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost)
        // Best-effort nudge to the agents that read the setting. No reply, and no
        // way to confirm delivery.
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("AppleKeyboardPreferencesChangedNotification"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true)
    }

    /// Opens System Settings on the Keyboard pane, where "Press 🌐 key to" lives.
    static func openKeyboardSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
}
