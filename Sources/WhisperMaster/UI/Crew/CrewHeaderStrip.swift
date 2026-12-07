import AppKit
import SwiftUI

/// The open panel that adds a project folder. It runs on a click only.
enum CrewFolderPicker {
    /// The reason the folder was not taken, or nil when the console took it (or the person cancelled).
    @MainActor static func choose(for console: CrewConsole) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use this folder"
        panel.message = "Choose a project folder that has a .crew/crew.json."
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return console.addProject(url.path)
    }
}

/// The strip under the page header: the project, the level, the account and the stop. A person
/// reads it to know where a task goes and how far it may go.
struct CrewHeaderStrip: View {
    let console: CrewConsole
    @State private var refusal: String?
    @Environment(\.isSnapshot) private var isSnapshot

    /// The words after the level, for the chip: "L2 ASKS FIRST".
    static func levelWords(_ level: String) -> String {
        switch level {
        case "L0": return "reads only"
        case "L1": return "plans only"
        case "L2": return "asks first"
        case "L3": return "on its own"
        default: return "unattended"
        }
    }

    /// What the login chip says. The pin is the proof of a login, so it wins. `budget.account` is a free label that
    /// the kit keeps beside it: with the pin not read, the chip shows that label as it always did.
    enum LoginChip: Equatable {
        case runsAs(String)
        case notPinned
        case account(String)
    }

    static func loginChoice(pin: CrewPin, account: String?) -> LoginChip? {
        switch pin {
        case .set: return .runsAs(pin.label ?? "")
        case .unset: return .notPinned
        case .unknown: return account.flatMap { $0.isEmpty ? nil : .account($0) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack(spacing: Theme.Space.sm) {
                projectMenu
                levelChip
                loginChip
                if console.isStopped {
                    StripChip(label: nil, value: "Stopped", glyph: "square.fill", tint: Theme.danger, fill: Theme.dangerSoft)
                }
                Spacer(minLength: 0)
            }
            if let refusal {
                Text(refusal).font(Typography.caption).foregroundStyle(Theme.danger)
            }
        }
    }

    // MARK: Project

    @ViewBuilder private var projectMenu: some View {
        if isSnapshot {
            projectLabel
        } else {
            Menu {
                ForEach(console.projects, id: \.self) { path in
                    Button { console.selectProject(path) } label: {
                        if path == console.project {
                            Label(AgentSession.repoName(fromPath: path), systemImage: "checkmark")
                        } else {
                            Text(AgentSession.repoName(fromPath: path))
                        }
                    }
                }
                if !console.projects.isEmpty { Divider() }
                Button("Add folder\u{2026}") { refusal = CrewFolderPicker.choose(for: console) }
            } label: {
                projectLabel
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Project")
        }
    }

    private var projectLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
            Text(console.project.map(AgentSession.repoName(fromPath:)) ?? "Choose a project")
                .font(Typography.bodyMedium)
                .foregroundStyle(Theme.textPrimary)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(Capsule(style: .continuous).fill(Theme.surface))
        .overlay(Capsule(style: .continuous).strokeBorder(Theme.strokeStrong, lineWidth: 1))
    }

    // MARK: Login

    @ViewBuilder private var loginChip: some View {
        switch Self.loginChoice(pin: console.pin, account: console.budget?.account) {
        case .runsAs(let label)?:
            StripChip(label: "Runs as", value: label, tint: Theme.textSecondary, fill: Theme.surfaceSunken)
        case .notPinned?:
            StripChip(label: nil, value: "Login not pinned", glyph: "exclamationmark.triangle.fill",
                      tint: Theme.warning, fill: Theme.warningSoft)
        case .account(let account)?:
            StripChip(label: "Acct", value: account, tint: Theme.textSecondary, fill: Theme.surfaceSunken)
        case nil:
            EmptyView()
        }
    }

    // MARK: Level

    @ViewBuilder private var levelChip: some View {
        if let note = console.levelNote {
            StripChip(label: nil, value: note, tint: Theme.warning, fill: Theme.warningSoft)
        } else if let level = console.budget?.level {
            StripChip(label: nil, value: "\(level) \(Self.levelWords(level))", tint: Theme.accent2, fill: Theme.Signal.soft)
        }
    }
}

/// A small mono capsule on paper.
private struct StripChip: View {
    let label: String?
    let value: String
    var glyph: String?
    let tint: Color
    let fill: Color

    init(label: String?, value: String, glyph: String? = nil, tint: Color, fill: Color) {
        self.label = label
        self.value = value
        self.glyph = glyph
        self.tint = tint
        self.fill = fill
    }

    var body: some View {
        HStack(spacing: 6) {
            if let glyph { Image(systemName: glyph).font(.system(size: 8, weight: .bold)) }
            if let label { Text(label).textCase(.uppercase).foregroundStyle(Theme.textTertiary) }
            Text(value).textCase(label == nil ? .uppercase : nil)
        }
        .font(Typography.monoSmall)
        .tracking(0.8)
        .foregroundStyle(tint)
        .lineLimit(1)
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(Capsule(style: .continuous).fill(fill))
        .accessibilityElement(children: .combine)
    }
}
