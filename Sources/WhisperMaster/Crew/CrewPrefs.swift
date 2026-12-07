import Foundation

/// How much one Crew task may think and spend, chosen once for every task the app
/// starts, by hand or by voice.
enum CrewDepth: String, CaseIterable, Codable, Sendable {
    case quick, standard, deep

    var title: String { rawValue.capitalized }

    /// What `crew run` gets after `--quiet`. Standard adds nothing, so the argv stays what
    /// `crew.json` says. The flags change the lead's session only.
    var flags: [String] {
        switch self {
        case .quick: return ["--model", "sonnet", "--effort", "low", "--max-usd", "1.0"]
        case .standard: return []
        case .deep: return ["--effort", "xhigh"]
        }
    }

    /// The flags of a run that continues an approved plan: the same model and effort, and
    /// no dollar cap of its own, because the plan was paid for under the first cap.
    var continuedFlags: [String] {
        guard let cap = flags.firstIndex(of: "--max-usd") else { return flags }
        return Array(flags[..<cap])
    }
}

/// What the Crew console remembers, in one key of `UserDefaults`. It reads what it knows and
/// keeps the rest at its default, so a build that adds or drops a key still loads it.
struct CrewPrefs: Codable, Equatable, Sendable {
    static let defaultsKey = "WhisperMaster.crewConsole.v1"
    static let dismissedLimit = 50

    /// The project the console works in. Once chosen it does not move with the events.
    var project: String?
    /// The folders the person added, which the events may not show.
    var projects: [String] = []
    var depth = CrewDepth.standard
    /// How a task that you type tells you it is done. A task that you speak always answers aloud.
    var tellMe = CrewTellMe.notch
    /// Tasks the person set aside with Not now, oldest first. The app writes nothing into the
    /// project, so the choice lives here.
    private(set) var dismissed: [String] = []

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        project = try? values.decodeIfPresent(String.self, forKey: .project)
        projects = (try? values.decodeIfPresent([String].self, forKey: .projects)) ?? []
        depth = (try? values.decodeIfPresent(String.self, forKey: .depth)).flatMap { CrewDepth(rawValue: $0) } ?? .standard
        tellMe = (try? values.decodeIfPresent(String.self, forKey: .tellMe)).flatMap { CrewTellMe(rawValue: $0) } ?? .notch
        let saved = (try? values.decodeIfPresent([String].self, forKey: .dismissed)) ?? []
        dismissed = Array(saved.suffix(Self.dismissedLimit))
    }

    mutating func dismiss(_ id: String) {
        dismissed.removeAll { $0 == id }
        dismissed.append(id)
        dismissed = Array(dismissed.suffix(Self.dismissedLimit))
    }

    mutating func restore(_ id: String) {
        dismissed.removeAll { $0 == id }
    }

    static func load(_ defaults: UserDefaults = .standard) -> CrewPrefs {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(CrewPrefs.self, from: $0) } ?? CrewPrefs()
    }

    func save(_ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}
