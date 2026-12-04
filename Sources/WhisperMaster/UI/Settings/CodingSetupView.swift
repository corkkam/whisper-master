import SwiftUI

/// What the Coding tab shows. Never Shed's "not running" page, which was a dead end
/// (owner, 2026-12-01 and 2026-12-04): with no Shed, a build with the Crew shows the
/// Crew console, and any other build shows `CodingSetupView`.
enum CodingPage: Equatable {
    case shed, crew, setup

    static func pick(shedAvailable: Bool, crewAvailable: Bool) -> CodingPage {
        shedAvailable ? .shed : (crewAvailable ? .crew : .setup)
    }
}

/// The Coding tab when nothing answers: what the tab is for, and the two things a
/// person can do about it here.
struct CodingSetupView: View {
    let state: AppState
    let openAgentSettings: () -> Void
    @State private var checking = false

    private var shed: ShedAgents { state.agents.shed }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: SettingsSection.coding.icon)
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(Theme.textTertiary)
            Text("Connect your coding sessions")
                .font(Typography.heading(20, relativeTo: .title3))
                .foregroundStyle(Theme.textPrimary)
            Text(message)
                .font(Typography.body)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button(checking ? "Checking…" : "Check again") {
                    checking = true
                    Task {
                        await shed.refresh()
                        checking = false
                    }
                }
                .primaryButton()
                .disabled(checking || !shed.isEnabled)
                Button("Open Coding agents settings", action: openAgentSettings)
                    .outlinedButton()
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(28)
        .glassCard()
    }

    private var message: String {
        shed.isEnabled
            ? "Your Claude Code and Codex sessions show here when Shed runs on this Mac. "
                + "Start Shed, then check again. If Shed runs at another address, set it in Coding agents."
            : "Shed is turned off in Coding agents. Turn it on to see your Claude Code and Codex sessions here."
    }
}
