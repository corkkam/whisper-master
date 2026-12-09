import SwiftUI

/// Maps the current app state to the indicator shown inside the notch surface.
///
/// Priority: an in-flight model **download** shows determinate progress; a
/// **failure** shows an error glyph plus a short reason; a finished **polish**
/// shows the rewritten transcript for a beat; any **working** state shows the
/// dictation line (the state in words plus the orb — listening while recording,
/// thinking while the on-device polish runs, and *never* the transcript as it
/// streams); a just-landed transcript turns the orb into the **delivered** check, in the
/// orb's own slot and with no word; the
/// **Ready notice** after setup says the speech files are ready; otherwise nothing.
struct DictationStatusView: View {
    let state: AppState
    /// The transcript already wrapped for the current band width. Resolved by the
    /// owner so the band's height and this view's line count can't disagree.
    var transcript: NotchTranscriptModel = NotchTranscriptModel()
    /// What the band is doing, resolved by the owner so the light in the surface
    /// and the content inside it can't disagree about the state.
    var activity: NotchActivity = .idle
    /// Metrics for the notch row, when the status is being drawn *in* the menu bar
    /// rather than in a band below it. `nil` keeps the band's own metrics.
    var rowOrbSize: CGFloat?
    var rowVerticalInset: CGFloat?
    /// Ceiling on the leading state word in the row form, where it has to stay
    /// inside the wing beside the camera housing. `nil` in the band form, which
    /// runs below the housing and has the whole surface to use.
    var rowLabelMaxWidth: CGFloat?
    /// The day, for the leading edge. Present only in the row form, and only when
    /// something is actually inside its horizon — see `NotchNowRow`.
    var ambient: NotchAmbientSlot?
    /// The x on the live bar. Drawn only while listening and `AppState.showsCaptureControls`.
    var onCancel: () -> Void = {}

    var body: some View {
        Group {
            switch activity {
            case .preparing where state.download != nil:
                downloadProgress(state.download?.fractionCompleted ?? 0)
            case .failed:
                failure
            case .polished:
                polishedBeat(state.polishedText ?? "")
            // The delivered beat is the same row: the orb cross-fades to a check in its
            // own slot, so the row must keep its identity from the live states into it.
            case .listening, .transcribing, .polishing, .preparing, .delivered:
                liveTranscript
            case .readyNotice:
                // The same one non-interactive line as a gentle reminder.
                NotchReminderBanner(text: readyNoticeText)
            case .idle:
                EmptyView()
            }
        }
    }

    // MARK: - State classification

    /// Which figure the orb draws for the current work. The live branch above only
    /// runs for states that have one, so the fallback is never reached in practice.
    private var orbMode: OrbView.Mode { activity.orbMode ?? .working }

    /// A short, human failure line — the status message with its diagnostic
    /// prefix stripped, or a friendly fallback when there's nothing to show.
    private var failureReason: String {
        let prefix = "Transcription failed: "
        var message = state.statusMessage
        if message.hasPrefix(prefix) { message = String(message.dropFirst(prefix.count)) }
        message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? "Dictation failed — try again" : message
    }

    /// The state in words — what the bar carries at its leading edge, and what
    /// VoiceOver announces the line as.
    private var liveStateWord: String {
        // Armed *or* still being carried out: the chord's arm is consumed at the stop,
        // but the assistant works on for a beat after it and the band shouldn't
        // suddenly re-caption itself as an ordinary dictation mid-command.
        activity.label(
            holdToTalk: keyIsHoldingItOpen,
            commandCapture: state.commandCaptureArmed || state.commandAgentRunning,
            agentActivity: state.agentActivity,
            remoteMark: state.commandAgentTier.remoteName,
            silentInput: state.silentInputName)
    }

    /// "I'm ready." with the key the user chose, or the typing-off line.
    private var readyNoticeText: String {
        OnboardingCopy(key: state.hotkey, holdToTalk: state.holdToTalkEnabled)
            .readyNotice(typingOn: state.readyNoticeTypingOn)
    }

    /// Whether the *key* is what's keeping the band open. False in toggle mode and
    /// while a double-tap has latched the session hands-free — both cases where
    /// the user has let go and the line needs to say why it's still listening. The x reads the
    /// same test (`AppState.keyHoldsCaptureOpen`).
    private var keyIsHoldingItOpen: Bool {
        state.keyHoldsCaptureOpen
    }

    // MARK: - Subviews

    /// The orb plus the state word — the whole recording → finalizing → polishing
    /// stretch. `transcript` is empty here by design: the band reports what the app
    /// is doing, and the words themselves land in the target app rather than being
    /// read back off the bezel (see `DictationPillContent.transcriptModel`).
    private var liveTranscript: some View {
        // Delivered: a check in the orb's slot and no word. The word would only repeat it.
        let delivered = activity == .delivered
        return NotchTranscriptRow(
            model: transcript,
            level: state.audioLevel,
            mode: orbMode,
            icon: delivered ? "checkmark.circle.fill" : nil,
            iconSize: NotchTranscriptRow.checkSize,
            tint: Theme.Notch.success,
            label: delivered ? "" : liveStateWord,
            accessibilityLabel: liveStateWord,
            orbSize: rowOrbSize,
            verticalInset: rowVerticalInset,
            labelMaxWidth: rowLabelMaxWidth,
            ambient: ambient,
            stateIsLive: activity == .listening,
            onCancel: activity == .listening && state.showsCaptureControls ? onCancel : nil
        )
    }

    /// The rewritten transcript, held for a beat so the polish is visible rather
    /// than a silent substitution.
    private func polishedBeat(_ text: String) -> some View {
        NotchTranscriptRow(
            model: transcript,
            icon: "sparkles",
            // Signal: the rewrite is the machine's work, not yours.
            tint: activity.accent ?? Theme.Notch.success,
            label: activity.label(holdToTalk: keyIsHoldingItOpen),
            accessibilityLabel: "Polished. \(text)"
        )
    }

    private var failure: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Theme.Notch.danger)
            Text(failureReason)
                .font(Typography.notchBody)
                .foregroundStyle(Theme.Notch.text)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, Theme.Space.md)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(failureReason)
    }

    private func downloadProgress(_ fraction: Double) -> some View {
        HStack(spacing: Theme.Space.sm) {
            ProgressView(value: fraction)
                .progressViewStyle(.circular)
                .tint(Theme.Notch.text)
                .scaleEffect(0.55)
                .frame(width: 14, height: 14)
            Text("\(Int(fraction * 100))%")
                .foregroundStyle(Theme.Notch.text)
                .font(Typography.notchBody)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Downloading \(Int(fraction * 100)) percent")
    }
}
