import SwiftUI

/// A coding agent asking to run something, in the notch.
///
/// Deliberately the **same object** as `NotchApprovalBanner`: same three answers,
/// same capsule fills, same rule that Always names what the grant covers. A
/// permission from Claude Code is the same question a connector write already asks,
/// so it should not be a second, differently-shaped card the user has to learn.
///
/// The one difference is the second line. A connector approval names the connection;
/// this names the **codebase**, because that is what identifies the session when
/// three of them are running and only one is asking.
///
/// A shell command or a link is not cut at the tail of a headline: the title says what
/// it is ("Run a shell command") and the command or link sits whole beneath the
/// codebase, up to four lines and then scrolling, in the view the connector card uses
/// (`NotchPayloadText`). Any other tool keeps its one-line headline.
struct NotchAgentAskBanner: View {
    let approval: AgentApproval
    /// The repository the asking session is in.
    let repo: String
    /// False for the Desk: a kunai Always is a session rule with no target, and a task
    /// it runs may send something that cannot be undone.
    var offersAlways = true
    let onResolve: (_ allow: Bool, _ always: Bool) -> Void

    var body: some View {
        NotchBannerRow(
            icon: "terminal",
            title: approval.showsPayload ? approval.cardTitle : approval.headline,
            accessibilityText: accessibilityText,
            // The payload is a command or a path the model composed, so its length is
            // unbounded. It gives way to the answers rather than pushing them past
            // the band's clip, where they would be invisible and unclickable.
            textGivesWayToTrailing: true,
            subtitle: {
                let context = repo.isEmpty ? approval.detail : repo
                if approval.showsPayload {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(context)
                        NotchPayloadText(text: approval.payload,
                                         lines: NotchAgentPanel.payloadLines(of: approval),
                                         identity: approval.requestID)
                    }
                } else {
                    Text(context)
                }
            },
            trailing: {
                HStack(spacing: NotchButton.spacing) {
                    choice("Once", .once, allow: true, always: false)
                    if offersAlways { choice("Always", .always, allow: true, always: true) }
                    choice("No", .no, allow: false, always: false)
                }
            })
    }

    /// VoiceOver gets the whole payload untruncated: a screen-reader user must not be
    /// asked to consent to something the layout abbreviated away.
    private var accessibilityText: String {
        "\(approval.headline). In \(repo). Choose \(offersAlways ? "once, always, or no" : "once or no")."
    }

    private func choice(
        _ title: String, _ answer: NotchConsentChoice.Answer, allow: Bool, always: Bool
    ) -> some View {
        // No read warning here: a coding agent's card has none.
        NotchConsentChoice(title: title, answer: answer, warned: false,
                           accessibilityLabel: label(allow: allow, always: always)) {
            onResolve(allow, always)
        }
    }

    private func label(allow: Bool, always: Bool) -> String {
        guard allow else { return "Don't allow" }
        // Always creates a standing rule for this session, so the spoken label says
        // exactly what it covers rather than "always allow".
        return always
            ? "Always allow \(approval.tool) in \(repo) for this session"
            : "Allow once"
    }
}
