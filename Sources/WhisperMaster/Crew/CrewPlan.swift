import Foundation

/// A task's plan as the console shows it: `plan.md` and `route.json`, parsed. Pure, so
/// a test feeds it text. A full plan has every section. A fast-path plan has only Goal,
/// Route and Steps. A missing or empty section gives an empty list or nil.
struct CrewPlan: Equatable, Sendable {
    /// The `# Plan: <title> (<id>)` line, without the id.
    var title: String?
    var goal: String?
    /// The path of each bullet under `## Files`: its first backticked word, else the bullet.
    /// shortcut: a "Read only" or "No change to" bullet counts as a file too; read Parts
    /// if the count must be exact.
    var files: [String] = []
    var steps: [String] = []
    var tests: [String] = []
    /// What the owner is asked. The rule of `CrewRuns.finish`: `## Open question`, else the
    /// Goal under "Approve this plan?".
    var question: String?
    /// `gate_tags` of `route.json`.
    var gates: [String] = []
    /// The advisers of every part of `route.json`, in order, each once.
    var advisers: [String] = []

    /// Nil when neither input gives anything.
    static func parse(plan: String?, route: Data?) -> CrewPlan? {
        var result = CrewPlan()
        if let plan {
            let sections = Self.sections(plan)
            result.title = Self.title(plan)
            result.goal = sections["goal"]
            result.files = Self.items(sections["files"]).map(Self.path)
            result.steps = Self.items(sections["steps"])
            result.tests = Self.items(sections["tests"])
            result.question = sections["open question"] ?? sections["goal"].map { "Approve this plan?\n" + $0 }
        }
        if let route { result.addRoute(route) }
        return result == CrewPlan() ? nil : result
    }

    // MARK: Plan

    /// The `# Plan` line, after its separator and before the task id.
    private static func title(_ plan: String) -> String? {
        guard let line = plan.components(separatedBy: "\n").first(where: { $0.hasPrefix("# Plan") && !($0.dropFirst(6).first?.isLetter ?? false) }) else { return nil }
        var text = line.dropFirst("# Plan".count).trimmingCharacters(in: CharacterSet(charactersIn: " :—–-"))
        if text.hasSuffix(")"), let open = text.range(of: " (t-", options: .backwards) {
            text = String(text[..<open.lowerBound])
        }
        return text.isEmpty ? nil : text
    }

    /// Each `## <name>` section, by lowercase name without a trailing "(...)". The first
    /// section of a name wins. An empty section, or one that says none, is left out.
    private static func sections(_ plan: String) -> [String: String] {
        var bodies: [String: [String]] = [:]
        var current: String?
        for line in plan.components(separatedBy: "\n") {
            if line.hasPrefix("## ") {
                var name = line.dropFirst(3).lowercased()
                if let open = name.range(of: " (") { name = String(name[..<open.lowerBound]) }
                name = name.trimmingCharacters(in: .whitespaces)
                current = bodies[name] == nil ? name : nil
                if let current { bodies[current] = [] }
            } else if let current {
                bodies[current]?.append(line)
            }
        }
        var result: [String: String] = [:]
        for (name, lines) in bodies {
            let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let bare = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            if !text.isEmpty, bare != "none", bare != "none yet" { result[name] = text }
        }
        return result
    }

    /// The bullets and numbered lines of a section.
    private static func items(_ body: String?) -> [String] {
        (body ?? "").components(separatedBy: "\n").compactMap { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("- ") || text.hasPrefix("* ") {
                return String(text.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            let digits = text.prefix { $0.isASCII && $0.isNumber }
            let rest = text.dropFirst(digits.count)
            if !digits.isEmpty, rest.hasPrefix(". ") || rest.hasPrefix(") ") {
                return String(rest.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            return nil
        }
    }

    private static func path(_ item: String) -> String {
        let parts = item.components(separatedBy: "`")
        return parts.count >= 3 && !parts[1].isEmpty ? parts[1] : item
    }

    // MARK: Route

    private mutating func addRoute(_ data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        let parts = (object["parts"] as? [String: Any] ?? [:])
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .compactMap { $0.value as? [String: Any] }
        gates = Self.unique(Self.strings(object["gate_tags"]) + parts.flatMap { Self.strings($0["gate_tags"]) })
        advisers = Self.unique(parts.flatMap { Self.strings($0["advisers"]) })
    }

    private static func strings(_ value: Any?) -> [String] { (value as? [Any] ?? []).compactMap { $0 as? String } }

    private static func unique(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }
}
