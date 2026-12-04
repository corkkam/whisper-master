import Foundation
import Observation

/// What the person typed on the Crew page and did not send: the task, the note for Approve, and the last task
/// that went (for the Up arrow). `CrewConsole` owns it, not the page: the Coding page is built again each time
/// the person opens another page, and a `@State` there would lose the text.
///
/// It is its own object so that a key press redraws the views that read it and not every view that reads the
/// console.
@MainActor
@Observable
final class CrewDraft {
    var draft = ""
    var note = ""
    var lastSent: String?

    /// The text for "Follow up" on a task that is over: the task, then its branch and its pull request when it
    /// has them. The person edits it and sends it as a new task, because the kit has no way to continue a
    /// finished task (`crew run` takes `--task-id` only with `--approved`). A branch is checked again here:
    /// the record checked it already, and this text goes into the box and on to a prompt.
    nonisolated static func followUp(for task: CrewTask) -> String {
        var facts: [String] = []
        if let branch = task.record?.branch.flatMap(CrewRunRecord.safeBranch) { facts.append("branch " + branch) }
        if let number = task.record?.pr.flatMap(CrewInk.pullNumber) { facts.append("PR #" + number) }
        let detail = facts.isEmpty ? "" : " (" + facts.joined(separator: ", ") + ")"
        return "Follow up on \"\(task.title)\"" + detail + ": "
    }
}

/// The two fields of the Crew page that take focus: the task in the composer, and the note in the Stage.
enum CrewFocus: Hashable {
    case task, note

    /// Where focus goes when the stage changes, or nil when it stays where it is. A plan that waits has its
    /// note focused. A page with nothing running has the task box focused, so a person can start to type at
    /// once and after a run ends. A run that works keeps the focus where the person put it.
    static func target(stage: CrewStage, stopped: Bool) -> CrewFocus? {
        if stopped { return nil }
        switch stage {
        case .idle, .finished: return .task
        case .deciding: return .note
        case .setup, .running, .external: return nil
        }
    }
}
