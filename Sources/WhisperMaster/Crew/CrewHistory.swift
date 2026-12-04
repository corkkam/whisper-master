import Foundation

/// What a run left in `<project>/.crew/tasks/<task>/run-<run_id>.json`: the task text, the
/// answer and what changed. The kit writes it, best effort, so an older kit leaves none.
struct CrewRunRecord: Equatable, Sendable {
    struct File: Equatable, Sendable {
        var path: String
        var added: Int
        var removed: Int
    }

    var task: String
    var result: String
    var truncated: Bool
    var branch: String?
    /// A `https://github.com/<owner>/<repo>/pull/<n>` link, else nil. The agent wrote it and a
    /// button opens it, so it is held to that shape.
    /// shortcut: github.com only; a GitHub Enterprise host needs its own pattern here and in the kit.
    var pr: String?
    /// Nil outside a git repository.
    var files: [File]?
    var untracked: Int?

    /// Nil unless `v` is 1. Each text is cut to the limit the kit writes it with.
    init?(data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["v"] as? Int == 1
        else { return nil }
        task = String((object["task"] as? String ?? "").prefix(4096))
        // The kit writes the final text whole, with the `crew_result` line the lead ends on.
        result = CrewResult(output: String((object["result"] as? String ?? "").prefix(8192))).text
        truncated = object["truncated"] as? Bool ?? false
        branch = (object["branch"] as? String).flatMap(Self.safeBranch)
        pr = (object["pr"] as? String).flatMap { Self.isPullRequest($0) ? $0 : nil }
        files = (object["files"] as? [[String: Any]])?.prefix(30).compactMap { file in
            (file["path"] as? String).map { File(path: $0, added: file["added"] as? Int ?? 0, removed: file["removed"] as? Int ?? 0) }
        }
        untracked = object["untracked"] as? Int
    }

    /// The branch name, or nil. The agent wrote it and a click copies it, so it must be one plain ref name: at
    /// most 100 of letters, digits, `.`, `_`, `/` and `-`, with no leading `-` (a shell reads it as an option)
    /// and no `..`. A name that fails is dropped, not cut: the card shows no chip and offers no Copy.
    /// `\z`, not `$`: ICU lets `$` match before a final newline.
    static func safeBranch(_ name: String) -> String? {
        name.range(of: "\\A[A-Za-z0-9._/-]{1,100}\\z", options: .regularExpression) != nil
            && !name.hasPrefix("-") && !name.contains("..") ? name : nil
    }

    static func isPullRequest(_ link: String) -> Bool {
        link.count <= 200 && link.range(
            of: "\\Ahttps://github\\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+\\z", options: .regularExpression) != nil
    }
}

/// One task of a project, from its `run` rows in the ledger.
struct CrewTask: Equatable, Identifiable, Sendable {
    /// From the last `run` row of the task.
    enum State: String, Sendable {
        case waiting, changed, noChange, blocked, stopped, error
    }

    var id: String
    var project: String
    /// The first line of the record's task, else the plan's title, else the first line of
    /// its Goal, else the id.
    var title: String
    var state: State
    /// The time of the last `run` row.
    var at: Date
    /// The cost of every run of the task.
    var costUSD: Double
    var runCount: Int
    /// The last run.
    var runID: String?
    /// The outcome of the last run (`ok`, `stopped`, `budget`, `window`, `error`, `crash`).
    var outcome: String?
    var durationMs: Int?
    var model: String?
    var effort: String?
    /// The five-hour window percent after the last run minus before it. Nil unless the row
    /// has both and the change is a believable percent. A window that reset during the run
    /// gives a negative number.
    var fiveHourDelta: Double?
    /// The task waits for the owner: it ended on a plan, nothing came after, it is not
    /// dismissed and it is under 14 days old.
    var needsYou = false
    var plan: CrewPlan?
    /// The record of the last run.
    var record: CrewRunRecord?
}

struct CrewHistorySnapshot: Equatable, Sendable {
    /// Newest first, at most `CrewHistory.rowLimit`. A task that needs the owner is always
    /// in the list.
    var tasks: [CrewTask] = []
    /// A `reserve` row has no `run` row yet and its `crew run` lives (under 30 minutes old when the
    /// row names no pid): a run is working now, from this app or from a terminal.
    var inFlight = false
}

/// The history of a project's Crew tasks, read from `.crew/ledger.jsonl` (its last 256 KiB),
/// the run records and the plans. It never writes. An actor, so the file reads run off the
/// main actor. A call stats the ledger and the newest task's folder, and reads again only
/// when one of them changed, so the console may call it every 2 s.
actor CrewHistory {
    static let inFlightWindow: TimeInterval = 30 * 60
    static let runLimit: TimeInterval = 24 * 3600
    static let needsYouWindow: TimeInterval = 14 * 24 * 3600
    /// The tasks a read returns. Each shown task costs up to 3 file reads, so 40 rows need the fill carried across
    /// reads (`Cached.carryFilled`): without it each change of the ledger would read about 120 files.
    static let rowLimit = 40
    private static let fileLimit = 128 * 1024

    private struct FileStamp: Equatable {
        var size: UInt64
        var modified: Date
    }

    private struct Stamp: Equatable {
        var ledger: FileStamp?
        var newestTask: FileStamp?
    }

    private struct Cached {
        var stamp: Stamp
        /// Newest first. `plan`, `record` and `title` are filled when a task is shown.
        var tasks: [CrewTask] = []
        /// The ids of the tasks that are filled.
        var detailed: Set<String> = []
        /// A `reserve` row came after the task's last `run` row.
        var resumed: Set<String> = []
        /// `reserve` rows that no `run` row closed, with the pid of the `crew run` that wrote each.
        var openReserves: [(at: Date, pid: Int32?)] = []

        /// Take the fill of the tasks that the last parse had already filled, so a change of the ledger reads the
        /// files of the new tasks only. A fill is carried only when it found the run's record (the kit writes a
        /// record once, after its ledger row, and a task that has a record is done) and the last run is the same:
        /// a task with no record may get one, and a new run gives the task a new record and a new plan.
        mutating func carryFilled(from old: Cached) {
            let filled = Dictionary(
                old.tasks.filter { old.detailed.contains($0.id) && $0.record != nil }.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first })
            for index in tasks.indices {
                guard let before = filled[tasks[index].id], before.runID == tasks[index].runID else { continue }
                tasks[index].record = before.record
                tasks[index].plan = before.plan
                tasks[index].title = before.title
                detailed.insert(tasks[index].id)
            }
        }
    }

    private let tailBytes: Int
    private var cache: [String: Cached] = [:]
    /// How many times a ledger was parsed. A test reads it to see that a call with nothing
    /// new does no file read of the ledger.
    private(set) var parseCount = 0
    /// How many tasks were filled (their record, plan and route read). A test reads it to see that a new parse
    /// of a ledger reads the files of the new tasks only.
    private(set) var fillCount = 0

    init(tailBytes: Int = 256 * 1024) {
        self.tailBytes = tailBytes
    }

    func read(project: String, dismissed: Set<String> = [], now: Date = Date()) -> CrewHistorySnapshot {
        var entry: Cached
        if let hit = cache[project], hit.stamp == Self.stamp(project, newest: hit.tasks.first?.id) {
            entry = hit
        } else {
            entry = parse(project)
            if let old = cache[project] { entry.carryFilled(from: old) }
        }
        let flags = entry.tasks.map { Self.needsYou($0, resumed: entry.resumed, dismissed: dismissed, now: now) }
        var chosen = Set(entry.tasks.indices.filter { flags[$0] }.prefix(Self.rowLimit))
        for index in entry.tasks.indices where chosen.count < Self.rowLimit { chosen.insert(index) }
        var tasks: [CrewTask] = []
        for index in chosen.sorted() {
            if entry.detailed.insert(entry.tasks[index].id).inserted {
                Self.fill(&entry.tasks[index])
                fillCount += 1
            }
            var task = entry.tasks[index]
            task.needsYou = flags[index]
            tasks.append(task)
        }
        cache[project] = entry
        let inFlight = entry.openReserves.contains { Self.works($0, now: now) }
        return CrewHistorySnapshot(tasks: tasks, inFlight: inFlight)
    }

    /// The ledger as it is now, with no cache, no plan and no record read, and on the calling thread: what a
    /// start or an Approve checks at the click, which may come while no page polls. Every task of the tail is
    /// returned, each with its state and `needsYou`, which leaves out the person's own Not now (a pref this
    /// type does not hold) and so only ever keeps a plan.
    /// shortcut: only the last 64 KiB (about 200 rows, a fourth of what `read` takes), parsed on the caller,
    /// so a click costs a few ms. A smaller tail can only miss: a task it does not list keeps its plan, and a
    /// reserve it does not reach is not seen (it is older than 200 rows, and a project has one writer). Read
    /// more, or off the main actor, if a caller ever asks in a loop.
    static func peek(project: String, tailBytes: Int = 64 * 1024, now: Date = Date()) -> CrewHistorySnapshot {
        let entry = parse(project, tailBytes: tailBytes)
        var tasks = entry.tasks
        for index in tasks.indices {
            tasks[index].needsYou = needsYou(tasks[index], resumed: entry.resumed, dismissed: [], now: now)
        }
        return CrewHistorySnapshot(tasks: tasks, inFlight: entry.openReserves.contains { works($0, now: now) })
    }

    /// A task waits for the owner: it ended on a plan, nothing came after, it is not dismissed and it is
    /// under 14 days old.
    private static func needsYou(_ task: CrewTask, resumed: Set<String>, dismissed: Set<String>, now: Date) -> Bool {
        task.state == .waiting && !resumed.contains(task.id) && !dismissed.contains(task.id)
            && now.timeIntervalSince(task.at) < needsYouWindow
    }

    // MARK: The ledger

    private struct Acc {
        var state = CrewTask.State.error
        var at = Date.distantPast
        var cost = 0.0
        var runs = 0
        var runID: String?
        var outcome: String?
        var durationMs: Int?
        var model: String?
        var effort: String?
        var delta: Double?
        var index = 0
    }

    private func parse(_ project: String) -> Cached {
        parseCount += 1
        return Self.parse(project, tailBytes: tailBytes)
    }

    private static func parse(_ project: String, tailBytes: Int) -> Cached {
        // The ledger is stamped before it is read, so a row that lands in between shows
        // as a change on the next call.
        let ledger = fileStamp(ledgerPath(project))
        var accs: [String: Acc] = [:]
        var reserves: [String: (at: Date, pid: Int32?)] = [:]
        var closed: Set<String> = []
        var lastReserve: [String: Int] = [:]
        var index = 0
        for line in (tail(ledgerPath(project), bytes: tailBytes) ?? "").components(separatedBy: "\n") {
            guard let row = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let kind = row["t"] as? String,
                  let at = (row["ts"] as? String).flatMap(CrewEvent.parse)
            else { continue }
            index += 1
            let runID = row["run_id"] as? String
            let taskID = (row["task_id"] as? String).flatMap(Self.taskID)
            switch kind {
            case "reserve":
                if let runID { reserves[runID] = (at, (row["pid"] as? Int).flatMap { Int32(exactly: $0) }.flatMap { $0 > 0 ? $0 : nil }) }
                if let taskID { lastReserve[taskID] = index }
            case "run":
                if let runID { closed.insert(runID) }
                guard row["purpose"] as? String == "task", let taskID else { continue }
                var acc = accs[taskID] ?? Acc()
                acc.state = Self.state(crewResult: row["crew_result"] as? String, outcome: row["outcome"] as? String)
                acc.at = at
                acc.cost += row["cost_usd"] as? Double ?? 0
                acc.runs += 1
                acc.runID = runID
                acc.outcome = row["outcome"] as? String
                acc.durationMs = row["duration_ms"] as? Int
                acc.model = row["model"] as? String
                acc.effort = row["effort"] as? String
                acc.delta = Self.fiveHour(row["win_after"])
                    .flatMap { after in Self.fiveHour(row["win_before"]).map { after - $0 } }
                    .flatMap { $0.isFinite && abs($0) <= 1000 ? $0 : nil }  // a ledger row is data, not a promise
                acc.index = index
                accs[taskID] = acc
            default:
                break
            }
        }
        let ordered = accs.sorted { $0.value.index > $1.value.index }
        let tasks = ordered.map { id, acc in
            CrewTask(id: id, project: project, title: id, state: acc.state, at: acc.at, costUSD: acc.cost,
                     runCount: acc.runs, runID: acc.runID, outcome: acc.outcome, durationMs: acc.durationMs,
                     model: acc.model, effort: acc.effort, fiveHourDelta: acc.delta)
        }
        return Cached(
            stamp: Stamp(ledger: ledger, newestTask: Self.stamp(project, newest: tasks.first?.id).newestTask),
            tasks: tasks,
            resumed: Set(ordered.filter { (lastReserve[$0.key] ?? 0) > $0.value.index }.map(\.key)),
            openReserves: reserves.filter { !closed.contains($0.key) }.map(\.value))
    }

    /// The task's state from its last `run` row. The outcome comes first: the kit sets
    /// `crew_result` to `no_change` for a run that ended with no result line, whatever
    /// the outcome.
    static func state(crewResult: String?, outcome: String?) -> CrewTask.State {
        switch outcome {
        case "stopped", "budget", "window": return .stopped  // a guard or a person stopped it: not a failure
        case "error", "crash": return .error
        default: break
        }
        switch crewResult {
        case "needs_approval": return .waiting
        case "changed": return .changed
        case "blocked": return .blocked
        default: return .noChange
        }
    }

    /// A reserve is a run at work while its `crew run` lives, and for 24 hours at most (a reused pid is not
    /// a run). A reserve with no pid, from an older kit, counts for 30 minutes.
    private static func works(_ reserve: (at: Date, pid: Int32?), now: Date) -> Bool {
        let age = now.timeIntervalSince(reserve.at)
        guard let pid = reserve.pid else { return age < inFlightWindow }
        return age < runLimit && (kill(pid, 0) == 0 || errno == EPERM)
    }

    private static func fiveHour(_ window: Any?) -> Double? {
        (window as? [String: Any])?["five_hour"] as? Double
    }

    /// The last `tailBytes` of the file, from its first whole line.
    private static func tail(_ path: String, bytes tailBytes: Int) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil, var data = try? handle.readToEnd() else { return nil }
        if start > 0 {
            guard let newline = data.firstIndex(of: 0x0A) else { return nil }
            data = Data(data[data.index(after: newline)...])
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Files

    private static func ledgerPath(_ project: String) -> String {
        (project as NSString).appendingPathComponent(".crew/ledger.jsonl")
    }

    private static func taskPath(_ project: String, _ task: String) -> String {
        (project as NSString).appendingPathComponent(".crew/tasks/" + task)
    }

    /// A task id as the kit accepts it (`TASK_ID_RE` in `crew/route.py`), or nil. It becomes part of a path
    /// and of an argument, whether it comes from the ledger or from the lead's own stdout.
    static func taskID(_ id: String) -> String? {
        id.range(of: "\\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\\z", options: .regularExpression) != nil ? id : nil
    }

    /// A ledger id becomes part of a path, so it must be one plain name.
    private static func isSafe(_ id: String) -> String? {
        id.range(of: "^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$", options: .regularExpression) != nil ? id : nil
    }

    private static func fileStamp(_ path: String) -> FileStamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modified = attributes[.modificationDate] as? Date
        else { return nil }
        return FileStamp(size: size, modified: modified)
    }

    /// The ledger and the folder of the newest task. The kit writes the record after the
    /// ledger row, and the new file moves the folder's date.
    private static func stamp(_ project: String, newest: String?) -> Stamp {
        Stamp(ledger: fileStamp(ledgerPath(project)), newestTask: newest.flatMap { fileStamp(taskPath(project, $0)) })
    }

    private static func read(_ path: String) -> Data? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: fileLimit + 1), data.count <= fileLimit else { return nil }
        return data
    }

    /// The record of the last run, the plan, and from them the title.
    private static func fill(_ task: inout CrewTask) {
        let folder = taskPath(task.project, task.id)
        task.record = task.runID.flatMap(isSafe)
            .flatMap { read(folder + "/run-" + $0 + ".json") }
            .flatMap { CrewRunRecord(data: $0) }
        task.plan = CrewPlan.parse(
            plan: read(folder + "/plan.md").map { String(decoding: $0, as: UTF8.self) },
            route: read(folder + "/route.json"))
        let candidates = [task.record?.task, task.plan?.title, task.plan?.goal]
        for text in candidates {
            let line = text?.components(separatedBy: "\n").first?.trimmingCharacters(in: .whitespaces) ?? ""
            if !line.isEmpty {
                task.title = String(line.prefix(200))
                return
            }
        }
    }
}
