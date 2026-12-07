import Foundation

/// Which Claude login a project's Crew runs as, read from `budget.config_dir` in `<project>/.crew/crew.json`.
/// One source feeds the header chip, the composer lock and the refusal at the click. The kit starts Claude on
/// whatever login the shell has when no folder is set, so an app that sent a task then could spend another account.
enum CrewPin: Equatable, Sendable {
    /// No file, or a file that is not a JSON object. The kit refuses on its own, so the app does not.
    case unknown
    /// The file has no folder: a missing `budget`, a missing key, null, a number, or a blank string. The kit
    /// treats a non-string as unpinned too (`config.py`).
    case unset
    /// A folder, as written. The kit checks that it exists when it runs.
    case set(String)

    static func read(_ data: Data?) -> CrewPin {
        guard let data, let file = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .unknown }
        guard let budget = file["budget"] as? [String: Any], let folder = budget["config_dir"] as? String,
              !folder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .unset }
        return .set(folder)
    }

    /// What the chip shows after "Runs as": the kit's `_folder_label`. A folder `~/.claude-shob` is "shob".
    /// shortcut: no `..` folding, because the label is for the eye and the kit checks the folder itself.
    var label: String? {
        guard case .set(let folder) = self else { return nil }
        let name = (folder as NSString).expandingTildeInPath
            .split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        var label = name.hasPrefix(".") ? String(name.dropFirst()) : name
        if label.hasPrefix("claude-") { label = String(label.dropFirst("claude-".count)) }
        return label.isEmpty ? folder : label
    }
}

/// The shell text that the Coding tab copies. The app never runs these: a person pastes them in Terminal, where
/// the kit can tell a person from an agent.
enum CrewShell {
    /// One shell word in single quotes. An apostrophe closes the quote, escapes itself and opens it again.
    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Lifts every STOP. It works from any folder (`_project(need=not glob)`).
    static func resumeCommand(shim: String) -> String { quote(shim) + " resume --global" }

    /// The pin command, to finish with the login folder. `config set` finds the project from the folder it runs in
    /// (it exits 8 outside a project), so the text starts with `cd`. The trailing space is part of it.
    static func pinCommand(project: String, shim: String) -> String {
        "cd " + quote(project) + " && " + quote(shim) + " config set config_dir "
    }
}
