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

/// The card above the Stage: the task, how deep it goes and what Send will do. While a plan waits
/// it becomes the note that goes with the approval and has no Send button. A run that works
/// locks it, and it keeps the draft.
struct CrewComposer: View {
    let console: CrewConsole
    /// The lead's name, or nil before the crew is read.
    let leadName: String?
    @Binding var draft: String
    @Binding var note: String
    /// Why the field does nothing now, or nil.
    let lockedBy: String?
    /// A plan waits, so the field is the note to the lead.
    let noteMode: Bool
    /// Send is the one primary button of the page.
    let primary: Bool
    let send: () -> Void

    @Environment(\.isSnapshot) private var isSnapshot

    private var name: String { leadName ?? "the Crew" }
    private var text: Binding<String> { noteMode ? $note : $draft }
    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(noteMode ? "Note to \(name) (optional)" : "Give \(name) a task")
            SettingsCard(boxed: true, contentPadding: runLocked ? 12 : 18) {
                if runLocked {
                    lockedRow
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        field
                        if !noteMode { depth }
                        pinHelp
                        if !noteMode || console.notice != nil { footer }
                    }
                }
            }
        }
    }

    /// A run works: the card is one row, and the Stage keeps the room. The draft waits in it.
    private var runLocked: Bool {
        guard lockedBy != nil, !noteMode, !console.isStopped else { return false }
        switch console.stage {
        case .running, .external: return true
        default: return false
        }
    }

    private var lockedRow: some View {
        HStack(spacing: Theme.Space.md) {
            Text(lockedBy ?? "").font(Typography.caption).foregroundStyle(Theme.textTertiary).lineLimit(1)
                .layoutPriority(1)
            if !draft.isEmpty {
                Text("\u{201C}\(draft)\u{201D}").font(Typography.subheadline).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 0)
            sendButton
        }
    }

    private var field: some View {
        let placeholder = noteMode
            ? "Add a note that goes with your approval."
            : "What should \(name) do? You can also hold fn + control and say it."
        return Group {
            if isSnapshot {
                Text(text.wrappedValue.isEmpty ? placeholder : text.wrappedValue)
                    .foregroundStyle(text.wrappedValue.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
            } else {
                TextField(placeholder, text: text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(2...6)
                    .tint(Theme.Ember.base)
                    .disabled(lockedBy != nil && !noteMode)
            }
        }
        .font(Typography.body)
        .padding(Theme.Space.md)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
            .fill(Theme.textPrimary.opacity(0.04)))
        .opacity(lockedBy != nil && !noteMode ? 0.6 : 1)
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
            if let refusal = console.notice ?? lockedBy.flatMap({ noteMode ? nil : $0 }) {
                Text(refusal)
                    .font(Typography.caption)
                    .foregroundStyle(console.notice != nil ? Theme.danger : Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !noteMode {
                summary
            }
            Spacer(minLength: 0)
            if !noteMode { sendButton }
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
