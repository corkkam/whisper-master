import Foundation

/// How a Crew task that you type tells you it is done. The final text always goes to the log
/// (Today, Recent answers). The notch and the voice are the choice.
///
/// A task that you speak keeps today's route: notch, log and voice. Speech/CLAUDE.md has one consent,
/// and it is that you asked out loud. A typed task asked nothing out loud, so it speaks only when
/// you pick `notchAndVoice`. Pure: no AppKit.
enum CrewTellMe: String, CaseIterable, Codable, Sendable {
    case quiet, notch, notchAndVoice

    var title: String {
        switch self {
        case .quiet: return "Quiet"
        case .notch: return "Notch"
        case .notchAndVoice: return "Notch and voice"
        }
    }

    /// Where the final text of a run goes besides the log. Only `CrewRuns.finish` asks. The plan
    /// question card, a refusal and a click on a face are not routed: they always show.
    /// `watching`: the Coding page is on screen, so the Stage already shows the end.
    static func route(spoken: Bool, pref: CrewTellMe, watching: Bool) -> (notch: Bool, voice: Bool) {
        if spoken { return (true, true) }
        if watching { return (false, false) }
        switch pref {
        case .quiet: return (false, false)
        case .notch: return (true, false)
        case .notchAndVoice: return (true, true)
        }
    }
}
