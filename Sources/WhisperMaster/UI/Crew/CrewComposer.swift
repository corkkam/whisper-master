import SwiftUI

/// A short row of choices in one sunken track, built like the Notes tab: the chosen one is a
/// soft signal pill with a low glow. Not a `Picker`, which is an AppKit control the snapshot
/// renderer cannot draw. The chosen value is a machine setting, so it is signal and not ember.
struct CrewChoicePills<Value: Hashable>: View {
    let options: [Value]
    let selected: Value?
    let title: (Value) -> String
    var enabled: (Value) -> Bool = { _ in true }
    let label: String
    let choose: (Value) -> Void

    @Environment(\.isEnabled) private var rowEnabled

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let isSelected = option == selected
                let usable = rowEnabled && enabled(option)
                // The chosen pill stays enabled when the row is locked, so it keeps its full ink: the level in
                // force during a run is the fact to read. It does nothing, as the model refuses a change.
                Button { if usable { choose(option) } } label: {
                    Text(title(option))
                        .font(Typography.sans(13, isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Theme.accent2 : Theme.textSecondary)
                        .opacity(usable || !isSelected ? 1 : 0.8)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background {
                            if isSelected {
                                let glow = Theme.shadowGlow(Theme.Signal.base)
                                Capsule(style: .continuous)
                                    .fill(Theme.Signal.soft)
                                    .shadow(color: glow.color.opacity(0.5), radius: glow.radius / 5, x: 0, y: glow.y / 5)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!usable && !isSelected)
                .opacity(usable || isSelected ? 1 : Theme.StateLayer.disabledContent + 0.2)
                .pointerCursor(isEnabled: usable)
                .accessibilityLabel(title(option))
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(3)
        .background(Capsule(style: .continuous).fill(Theme.surfaceSunken.opacity(0.55)))
        .overlay(Capsule(style: .continuous).strokeBorder(Theme.lineSoft, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// The card above the Stage: the task, how deep it goes and what Send will do. It stays above the Stage
/// in every state. While a run works it is one row with a live field, so a person can write the next task:
/// Send is off and says why. While a plan waits it is the same row with no typing, because the answer goes
/// in the Stage note and Command-Return there means Approve.
struct CrewComposer: View {
    let console: CrewConsole
    /// The lead's name, or nil before the crew is read.
    let leadName: String?
    @Binding var draft: String
    let focus: FocusState<CrewFocus?>.Binding
    /// Why Send does nothing now, or nil.
    let lockedBy: String?
    /// Send is the one primary button of the page.
    let primary: Bool
    let send: () -> Void

    @Environment(\.isSnapshot) private var isSnapshot

    private var name: String { leadName ?? "the Crew" }
    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var acceptsTyping: Bool {
        CrewConsole.composerAcceptsTyping(stage: console.stage, stopped: console.isStopped, unpinned: console.pin == .unset)
    }
    private var isDeciding: Bool {
        if case .deciding = console.stage { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Give \(name) a task")
            SettingsCard(boxed: true, contentPadding: oneRow ? 12 : 18) {
                // The field sits in one place in the tree in both forms. A run that starts or ends changes the
                // form, and a field that is built again drops its focus and its caret.
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: Theme.Space.md) {
                        field(compact: oneRow)
                        if oneRow { locked }
                    }
                    if !oneRow { depth }
                    // The pin command shows in every form but a working run, a plan that waits included.
                    if !oneRow || isDeciding { pinHelp }
                    if !oneRow {
                        footer
                    }
                }
            }
        }
    }

    /// A run works or a plan waits: the card is one row, and the Stage keeps the room.
    private var oneRow: Bool {
        guard lockedBy != nil, !console.isStopped else { return false }
        switch console.stage {
        case .running, .external, .deciding: return true
        default: return false
        }
    }

    /// The reason Send waits, and Send, at the end of the one row.
    @ViewBuilder private var locked: some View {
        Text(lockedBy ?? "")
            .font(Typography.caption)
            .foregroundStyle(Theme.textTertiary)
            .lineLimit(2)
            .multilineTextAlignment(.trailing)
            .frame(maxWidth: 270, alignment: .trailing)
        sendButton
    }

    private func field(compact: Bool) -> some View {
        let placeholder = compact ? "Next task for \(name)" : "What should \(name) do? You can also hold fn + control and say it."
        return Group {
            if isSnapshot {
                Text(draft.isEmpty ? placeholder : draft)
                    .foregroundStyle(draft.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                    .lineLimit(compact ? 1 : nil)
                    .frame(maxWidth: .infinity, minHeight: compact ? 0 : 44, alignment: .topLeading)
            } else {
                TextField(placeholder, text: $draft, axis: .vertical)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textFieldStyle(.plain)
                    .lineLimit(compact ? 1...3 : 2...6)
                    .tint(Theme.Ember.base)
                    .focused(focus, equals: .task)
                    // Fires in a vertical field too (checked in a hosted window on the macOS 26 SDK, 2026-12-04).
                    .onKeyPress(.upArrow) { recallLastSent() }
                    .disabled(!acceptsTyping)
            }
        }
        .font(Typography.body)
        .padding(Theme.Space.md)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
            .fill(Theme.textPrimary.opacity(0.04)))
        .opacity(acceptsTyping ? 1 : 0.6)
    }

    /// The Up arrow in an empty field puts the last sent task back, as a shell does.
    private func recallLastSent() -> KeyPress.Result {
        guard draft.isEmpty, let last = console.drafts.lastSent else { return .ignored }
        draft = last
        return .handled
    }

    private var depth: some View {
        HStack(spacing: Theme.Space.md) {
            Text("Depth").monoLabel().foregroundStyle(Theme.textTertiary)
            CrewChoicePills(
                options: CrewDepth.allCases, selected: console.kitOutdated ? .standard : console.depth,
                title: \.title, enabled: { !console.kitOutdated || $0 == .standard },
                label: "How deep the task goes", choose: { console.setDepth($0) })
            Text("Voice tasks use this too.")
                .font(Typography.caption)
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
        }
    }

    /// A project with no login pinned starts nothing (`CrewRuns.notPinnedNotice`). The box says so before any click and
    /// copies the command. The folder is the person's to add: the app never lists their login folders and never
    /// runs `config set`.
    static let pinCaption = "Add the folder of your Claude login after the command, for example ~/.claude-NAME."

    @ViewBuilder private var pinHelp: some View {
        if console.pin == .unset, let command = console.pinCommand {
            VStack(alignment: .leading, spacing: 8) {
                CrewCopyButton(title: "Copy the pin command", text: command)
                Text(Self.pinCaption).font(Typography.caption).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    /// What Send will do: the model, the effort and the dollar stop the kit's own dry run names.
    @ViewBuilder private var summary: some View {
        if console.kitOutdated {
            Text("Update the Crew kit to choose a depth.")
                .font(Typography.caption)
                .foregroundStyle(Theme.warning)
        } else if let line = console.depthSummary {
            Text(line)
                .font(Typography.monoSmall)
                .tracking(1)
                .textCase(.uppercase)
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(2)
                .help("The depth changes the lead's own session. The advisers keep their own models.")
        }
    }

    private var footer: some View {
        HStack(spacing: Theme.Space.md) {
            if let refusal = console.notice ?? lockedBy {
                Text(refusal)
                    .font(Typography.caption)
                    .foregroundStyle(console.notice != nil ? Theme.danger : Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                summary
            }
            Spacer(minLength: 0)
            sendButton
        }
    }

    @ViewBuilder private var sendButton: some View {
        let button = Button("Send to \(name)", action: send).disabled(empty || lockedBy != nil)
        if primary {
            button.primaryButton().keyboardShortcut(.return, modifiers: .command)
        } else {
            button.secondaryButton()
        }
    }
}
