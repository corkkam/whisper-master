import Foundation

/// `crew budget --json`: the level, the plan windows and what today cost. Every field is
/// optional, so a kit that adds or drops a key still decodes.
/// shortcut: a field of another type fails the whole decode and the console shows no
/// gauges; decode each field on its own if a kit release ever retypes one.
struct CrewBudget: Decodable, Equatable, Sendable {
    /// One plan window. `unknown` is true when the reading is too old to trust: the
    /// number can still be there (a live file showed 98 with an age of 5.9 days).
    struct Window: Decodable, Equatable, Sendable {
        var usedPct: Double?
        var limitPct: Double?
        var unknown: Bool?
        var ageSeconds: Double?

        /// The percent to draw, only when the kit says the reading holds.
        var reading: Double? { unknown == false ? usedPct : nil }

        private enum CodingKeys: String, CodingKey {
            case usedPct = "used_pct", limitPct = "limit_pct", unknown, ageSeconds = "age_s"
        }
    }

    struct Windows: Decodable, Equatable, Sendable {
        var fiveHour: Window?
        var sevenDay: Window?

        private enum CodingKeys: String, CodingKey { case fiveHour = "five_hour", sevenDay = "seven_day" }
    }

    struct Today: Decodable, Equatable, Sendable {
        var spentUSD: Double?
        var capUSD: Double?

        private enum CodingKeys: String, CodingKey { case spentUSD = "spent_usd", capUSD = "cap_usd" }
    }

    struct Stop: Decodable, Equatable, Sendable {
        var project: Bool?
        var global: Bool?
    }

    /// A dollar value with the bounds the kit accepts for it.
    struct Cap: Decodable, Equatable, Sendable {
        var value: Double?
        var min: Double?
        var max: Double?
    }

    /// `crew config get --json`.
    struct Config: Decodable, Equatable, Sendable {
        var taskCap: Cap?
        /// A run holds a reserve under 30 minutes old, so the kit refuses a write.
        var inFlight: Bool?

        private enum CodingKeys: String, CodingKey { case taskCap = "task_cap_usd", inFlight = "in_flight" }
    }

    /// `crew config set <key> <value> --json`.
    struct SetResult: Decodable, Equatable, Sendable {
        var ok: Bool?
        var key: String?
        var old: Double?
        var new: Double?
        var error: String?
    }

    var account: String?
    /// The level that runs now, and the level that `crew.json` sets. A demote lowers the first.
    var level: String?
    var configuredLevel: String?
    var stop: Stop?
    var windows: Windows?
    var overage: Bool?
    var today: Today?

    var fiveHour: Window? { windows?.fiveHour }
    var sevenDay: Window? { windows?.sevenDay }

    private enum CodingKeys: String, CodingKey {
        case account, level, configuredLevel = "configured_level", stop, windows, overage, today
    }
}
