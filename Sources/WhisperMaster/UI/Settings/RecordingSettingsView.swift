import SwiftUI

/// Dictation section: the push-to-talk key + the behavior toggles. The coding
/// agents controls that used to sit under this moved to their own sub-page
/// (`AgentSettingsView`); the notch toggles moved into the General card.
struct RecordingSettingsView: View {
    let viewModel: DictationViewModel
    @Bindable var state: AppState
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            SectionLabel("Dictation")
            SettingsCard {
                SettingsRow("Push-to-talk key",
                            subtitle: "Press and hold to dictate anywhere on your Mac. "
                                + "Double-tap to keep dictating hands-free.") {
                    hotkeyMenu
                }
                fnTapStatusNote
                if showsOldClaimNote {
                    oldClaimNote
                }
                RowDivider()
                SettingsRow("Hold-to-talk",
                            subtitle: "Hold the key while you speak. Off makes it a toggle.") {
                    ThemeToggle(isOn: $state.holdToTalkEnabled, label: "Hold-to-talk")
                }
                RowDivider()
                SettingsRow("Pause music while you speak",
                            subtitle: "Music and video stop when you start dictating, "
                                + "and play again when you are done.") {
                    ThemeToggle(isOn: $state.pauseMediaWhileListening,
                                label: "Pause music while you speak")
                }
                RowDivider()
                SettingsRow("Play start / stop sound",
                            subtitle: "Subtle click when recording begins or ends.") {
                    ThemeToggle(isOn: $state.soundEnabled, label: "Play start / stop sound")
                }
            }

            // Both persist already (`nowSurfaceEnabled`, `quickActionsEnabled`: defaults keys).
            // The sound switch stays in Dictation above, with the other recording behaviour.
            SectionLabel("Notch")
            SettingsCard {
                SettingsRow("Show my day on the notch",
                            subtitle: "A meeting about to start, or a reminder that is late. "
                                + "Nothing shows when your day is quiet.") {
                    ThemeToggle(isOn: $state.nowSurfaceEnabled, label: "Show my day on the notch")
                }
                RowDivider()
                SettingsRow("Open the panel on hover",
                            subtitle: "Rest the pointer on the notch to see today, your notes "
                                + "and a few switches.") {
                    ThemeToggle(isOn: $state.quickActionsEnabled, label: "Open the panel on hover")
                }
            }
        }
    }

    // MARK: - The Globe key

    /// What `FnKeyTap` is doing, in plain words. While the tap holds the key the
    /// line is quiet (no box, no button); when it does not, macOS can also act on the
    /// Globe key, and the box says so and where to fix it. Not verified on hardware yet.
    @ViewBuilder
    private var fnTapStatusNote: some View {
        switch state.fnKeyTapStatus {
        case .notNeeded:
            EmptyView()
        case .live:
            Text("While Typing.sucks is open, the Globe key only dictates. "
                + "Choose another key to keep the macOS Globe action.")
                .font(Typography.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 12)
        case .needsAccessibility:
            fnTapWarning("macOS can also open the emoji picker when you press the Globe key. "
                + "Allow Accessibility and Typing.sucks stops it.")
        case .failed:
            fnTapWarning("Typing.sucks cannot hold the Globe key right now, so macOS can also "
                + "act on it. Switch Accessibility off and on for Typing.sucks, or choose "
                + "another key.")
        }
    }

    private func fnTapWarning(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.warning)
            VStack(alignment: .leading, spacing: 8) {
                Text(message)
                    .font(Typography.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Button("Open Accessibility settings") {
                        PermissionsManager().openAccessibilitySettings()
                    }
                    .secondaryButton()
                    Button("Open Keyboard settings") { FnKeyBehavior.openKeyboardSettings() }
                        .textButton()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                .fill(Theme.warningSoft)
        )
    }

    /// Bumped after we undo the old claim, so `showsOldClaimNote` — which reads
    /// `UserDefaults`, not observable state — is re-evaluated and the note clears.
    @State private var claimToken = 0

    /// True on an install whose earlier build set the system Globe preference.
    private var showsOldClaimNote: Bool {
        _ = claimToken
        return FnKeyBehavior.claimedPreviousBehavior != nil
    }

    /// One plain note, no success colour: the person is told what an earlier version
    /// did and can undo it. Nothing writes that preference any more.
    private var oldClaimNote: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("An earlier version set a macOS preference for the Globe key. "
                + "Typing.sucks does not need it now.")
                .font(Typography.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Undo that change") {
                FnKeyBehavior.restoreSystemFnBehavior()
                claimToken += 1
                Analytics.shared.send(.fnKeyClaim(restored: true))
            }
            .textButton()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var hotkeyMenu: some View {
        if isSnapshot {
            hotkeyLabel
        } else {
            Picker("", selection: Binding(
                get: { state.hotkey },
                set: { viewModel.updateHotkey($0) }
            )) {
                ForEach(HotkeyManager.HotkeyOption.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .tint(Theme.accent)
            .fixedSize()
        }
    }

    private var hotkeyLabel: some View {
        HStack(spacing: 9) {
            Text(state.hotkey.compactName)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.textPrimary)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                .fill(Theme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                .strokeBorder(Theme.strokeStrong, lineWidth: 1)
        )
    }
}
