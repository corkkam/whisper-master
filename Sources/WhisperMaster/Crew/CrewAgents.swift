import Foundation
import Observation

/// The Crew agents of the projects on this Mac, as the right-edge rail shows them.
/// It reads `<crewHome>/events.jsonl` and each project's `.crew/crew.json`. It
/// writes one file only: `<crewHome>/STOP`. Held beside `ShedAgents`.
///
/// Dormant until `start()`, so tests and the snapshot renderer start no loop. The
/// 1 s loop only calls `step()`. Tests call `step()` with a test clock. All file
/// reads run in `CrewReader`, off the main actor.
@MainActor
@Observable
final class CrewAgents {

    /// What the rail shows now: the visibility rule already applied.
    private(set) var items: [AgentRailItem] = []
    /// The events file exists.
    private(set) var isAvailable = false
    /// Any agent is not idle or asleep, or was so within the last 60 s.
    private(set) var isActive = false
    /// Any agent is waiting or in error.
    private(set) var needsYou = false
    /// The project the person chose (`pinnedProject`), else the Crew project with the
    /// newest event, where the app starts a task (`CrewRuns`). A project in a temporary
    /// folder is a kit test and is skipped.
    private(set) var project: String?
    /// Every member of `project`'s crew with its state, lead first: the Coding tab's
    /// team list. Helpers are left out, as on the rail.
    private(set) var team: [AgentRailItem] = []
    /// `<crewHome>/STOP` is set, so every Crew run is stopped.
    private(set) var stopped = false
    /// What the STOP file says and whether this app wrote it. Nil while there is no STOP.
    private(set) var stopInfo: CrewStop?
    /// Which Claude login `project` runs as, read from its `crew.json` with the roster. Unknown until the first
    /// read of that project, and again after the project changes.
    private(set) var pin = CrewPin.unknown
    /// The projects seen in events, newest first, at most 8. A project counts when it is not
    /// a kit test and its `crew.json` has a lead. It stays after its events leave the
    /// reducer (6 hours), so the console can offer it.
    private(set) var knownProjects: [String] = []
    /// What the run of `project` has done so far.
    private(set) var tally = CrewRunTally()
    /// What the run of `project` did and when, as marks in time. The Stage draws it.
    private(set) var trace = CrewTrace()
    /// The project that the console chose. It wins over the newest event and over a
    /// restart, and its crew shows with no events at all.
    var pinnedProject: String? {
        didSet {
            if let pinned = pinnedProject, pinned != project {
                project = pinned
                pin = .unknown
            }
        }
    }
    /// The `crewFacesAlwaysShow` setting: keep the leads on screen after the active time.
    var showLeadWhenIdle = false {
        didSet { if oldValue != showLeadWhenIdle { publish() } }
    }

    static let activeHold: TimeInterval = 60
    static let knownLimit = 8
    /// The defaults key that holds the exact STOP line this app wrote. A STOP is the app's only when the file
    /// still holds that line.
    static let appStopKey = "crew.appStopLine"

    @ObservationIgnored let crewHome: URL
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var reader: CrewReader
    /// Moves on each stop(), so a read that was in flight is dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var rosters: [String: CrewRoster.Members] = [:]
    @ObservationIgnored private var reducer = CrewReducer()
    @ObservationIgnored private var all: [AgentRailItem] = []
    /// The newest event of each project that is not a kit test, and its tally.
    @ObservationIgnored private var seen: [String: Date] = [:]
    @ObservationIgnored private var tallies: [String: CrewRunTally] = [:]
    @ObservationIgnored private var traces: [String: CrewTrace] = [:]
    @ObservationIgnored private var lastActiveAt: Date?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// `CREW_HOME` moves the folder (for tests). Else it is `~/.crew`.
    nonisolated static func defaultHome(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let path = environment["CREW_HOME"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".crew")
    }

    init(crewHome: URL = CrewAgents.defaultHome(), now: @escaping () -> Date = Date.init,
         defaults: UserDefaults = .standard) {
        self.crewHome = crewHome
        self.clock = now
        self.defaults = defaults
        self.reader = CrewReader(crewHome: crewHome)
    }

    private var stopURL: URL { CrewReader.stopURL(crewHome) }

    // MARK: Lifecycle

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.step()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        // A new reader starts its tail at the first-read window again, so a restart
        // rebuilds recent state and does not read the whole backlog.
        generation += 1
        reader = CrewReader(crewHome: crewHome)
        reducer = CrewReducer()
        all = []
        rosters = [:]
        lastActiveAt = nil
        isAvailable = false
        isActive = false
        needsYou = false
        project = pinnedProject
        team = []
        stopped = false
        if stopInfo != nil { stopInfo = nil }
        if pin != .unknown { pin = .unknown }
        seen = [:]
        tallies = [:]
        traces = [:]
        if !knownProjects.isEmpty { knownProjects = [] }
        if tally != CrewRunTally() { tally = CrewRunTally() }
        if trace != CrewTrace() { trace = CrewTrace() }
        if !items.isEmpty { items = [] }
    }

    /// Writes the global STOP file. Every Crew run and guard reads it. True when this call made the file. It
    /// never replaces a STOP that is already there (`.withoutOverwriting` creates the file or fails, so there is no
    /// check and then write), and it saves the line only after it made the file. A person removes the file with
    /// `crew resume --global`.
    @discardableResult
    func stopAll() -> Bool {
        let line = CrewStop.appLine(at: clock())
        try? FileManager.default.createDirectory(at: crewHome, withIntermediateDirectories: true)
        do { try Data((line + "\n").utf8).write(to: stopURL, options: .withoutOverwriting) } catch { return false }
        defaults.set(line, forKey: Self.appStopKey)
        return true
    }

    /// Removes the global STOP file, but only one that this app wrote: it reads the file at the click and
    /// compares it with the saved line. A STOP from the kit stays, because `crew resume` is the kit's person check
    /// and its ledger row. True when it removed the file.
    /// shortcut: a read and then a remove, so a kit STOP that lands between them goes too. Both run in one main
    /// actor turn and the kit would have to write inside it. Close it with an exclusive lock if that ever shows.
    @discardableResult
    func resumeAll() -> Bool {
        let info = CrewStop.read(text: CrewReader.stopText(stopURL), appLine: defaults.string(forKey: Self.appStopKey))
        guard info.byApp, (try? FileManager.default.removeItem(at: stopURL)) != nil else { return false }
        defaults.removeObject(forKey: Self.appStopKey)
        return true
    }

    // MARK: One pass

    /// Read the new events off the main actor, apply them, move the clock, and
    /// publish what changed.
    func step() async {
        let started = generation
        var wanted = Set(reducer.entries.values.map(\.project)).union(seen.keys)
        if let pinnedProject { wanted.insert(pinnedProject) }
        let pass = await reader.read(projects: wanted)
        guard started == generation else { return }  // stop() came during the read
        let now = clock()
        for event in pass.events {
            reducer.apply(event)
            // A kit test leaves a new folder each time, so only a real project or the
            // pinned one is kept.
            guard !Self.isScratch(event.project) || event.project == pinnedProject else { continue }
            seen[event.project] = max(seen[event.project] ?? .distantPast, event.ts)
            tallies[event.project, default: CrewRunTally()].apply(event)
            traces[event.project, default: CrewTrace()].apply(event)
        }
        reducer.tick(now: now, globalStop: pass.stopped)
        rosters = pass.rosters
        all = reducer.items { [rosters] in (rosters[$0] ?? .init()).identity(agent: $1) }
        addMissingLeads()

        let busy = all.contains { Self.isBusy($0.state) }
        if busy { lastActiveAt = now }
        let active = busy || (lastActiveAt.map { now.timeIntervalSince($0) < Self.activeHold } ?? false)
        let needs = all.contains { $0.state == .waiting || $0.state == .error }
        if active != isActive { isActive = active }
        if pass.available != isAvailable { isAvailable = pass.available }
        if needs != needsYou { needsYou = needs }
        let newest = reducer.entries.values
            .filter { rosters[$0.project]?.leadID != nil && !Self.isScratch($0.project) }
            .max { $0.lastEventAt < $1.lastEventAt }?.project
        let chosen = pinnedProject ?? newest
        if chosen != project {
            project = chosen
            pin = .unknown
        }
        let known = seen.filter { rosters[$0.key]?.leadID != nil }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(Self.knownLimit).map(\.key)
        if known != knownProjects { knownProjects = known }
        let counted = chosen.flatMap { tallies[$0] } ?? CrewRunTally()
        if counted != tally { tally = counted }
        let drawn = chosen.flatMap { traces[$0] } ?? CrewTrace()
        if drawn != trace { trace = drawn }
        let members = chosen.map { project in
            AgentRail.ordered((rosters[project] ?? .init()).byID.keys.sorted().compactMap { agent in
                let key = CrewReducer.key(project: project, agent: agent)
                if let item = all.first(where: { $0.id == key }) { return item }
                return rosters[project]?.identity(agent: agent)
                    .map { AgentRailItem(id: key, identity: $0, state: .idle) }
            })
        } ?? []
        if members != team { team = members }
        if pass.stopped != stopped { stopped = pass.stopped }
        let info = pass.stopped ? CrewStop.read(text: pass.stopText, appLine: defaults.string(forKey: Self.appStopKey)) : nil
        if info != stopInfo { stopInfo = info }
        let pinned = chosen.flatMap { rosters[$0]?.pin } ?? .unknown
        if pinned != pin { pin = pinned }
        publish()
    }

    /// shortcut: a path test for the kit's smoke projects; add a project setting if a
    /// real crew ever lives in a temporary folder.
    nonisolated static func isScratch(_ path: String) -> Bool {
        ["/private/var/folders/", "/var/folders/", "/tmp/", "/private/tmp/"].contains { path.hasPrefix($0) }
    }

    /// Spec 12.4: each project with any key shows its lead. A lead with no key of
    /// its own gets an idle item.
    private func addMissingLeads() {
        let projects = Set(reducer.entries.values.map(\.project))
        for project in projects {
            guard let roster = rosters[project], let lead = roster.leadID,
                  let identity = roster.identity(agent: lead) else { continue }
            let id = CrewReducer.key(project: project, agent: lead)
            if !all.contains(where: { $0.id == id }) {
                all.append(AgentRailItem(id: id, identity: identity, state: .idle))
            }
        }
        all.sort { $0.id < $1.id }
    }

    private static func isBusy(_ state: AgentFaceState) -> Bool {
        state != .idle && state != .asleep
    }

    /// The visibility rule: while active, each lead and every busy agent. After
    /// that, nothing, or the leads only when `showLeadWhenIdle` is on.
    private func publish() {
        let visible: [AgentRailItem]
        if isActive {
            visible = all.filter { isLead($0) || Self.isBusy($0.state) }
        } else if showLeadWhenIdle {
            visible = all.filter(isLead)
        } else {
            visible = []
        }
        if visible != items { items = visible }
    }

    private func isLead(_ item: AgentRailItem) -> Bool {
        // The id is project + "/" + agent. An agent id has no "/".
        guard let slash = item.id.lastIndex(of: "/") else { return false }
        return rosters[String(item.id[..<slash])]?
            .isLead(agent: String(item.id[item.id.index(after: slash)...])) ?? false
    }

    // MARK: Snapshots and tests

    /// What a snapshot seeds besides the project and the team. One struct, so a later field is one more line.
    struct Extras {
        var stopped = false
        var stopInfo: CrewStop?
        var pin = CrewPin.unknown
        var tally = CrewRunTally()
        var trace = CrewTrace()
    }

    func seedTeamForSnapshot(project: String, team: [AgentRailItem], _ extras: Extras = Extras()) {
        self.project = project
        self.team = team
        stopped = extras.stopped
        stopInfo = extras.stopInfo
        pin = extras.pin
        tally = extras.tally
        trace = extras.trace
    }

    func seedForSnapshot(_ items: [AgentRailItem]) {
        self.items = items
        isAvailable = true
        isActive = !items.isEmpty
        needsYou = items.contains { $0.state == .waiting || $0.state == .error }
    }
}

/// The file reads of one `CrewAgents` pass. An actor, so they run off the main
/// actor. It returns values only.
actor CrewReader {
    struct Pass: Sendable {
        var events: [CrewEvent]
        var stopped: Bool
        /// The first bytes of the STOP file, read only when the file exists. Nil when it cannot be read.
        var stopText: String?
        var available: Bool
        var rosters: [String: CrewRoster.Members]
    }

    nonisolated static func stopURL(_ crewHome: URL) -> URL { crewHome.appendingPathComponent("STOP") }

    /// The first 256 bytes of the STOP file as text. Nil when it is missing, unreadable or not UTF-8.
    nonisolated static func stopText(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 256)).flatMap { String(data: $0, encoding: .utf8) }
    }

    private let tail: CrewEventTail
    private let roster = CrewRoster()
    private let stopPath: String

    init(crewHome: URL) {
        tail = CrewEventTail(url: crewHome.appendingPathComponent("events.jsonl"))
        stopPath = Self.stopURL(crewHome).path
    }

    /// `projects` are the projects that already have keys. The projects of new
    /// events are added, so the result covers every key after the events apply.
    func read(projects: Set<String>) -> Pass {
        let events = tail.poll()
        var all = projects
        for event in events { all.insert(event.project) }
        var rosters: [String: CrewRoster.Members] = [:]
        for project in all { rosters[project] = roster.members(project: project) }
        let stopped = FileManager.default.fileExists(atPath: stopPath)
        return Pass(
            events: events,
            stopped: stopped,
            stopText: stopped ? Self.stopText(URL(fileURLWithPath: stopPath)) : nil,
            available: FileManager.default.fileExists(atPath: tail.url.path),
            rosters: rosters)
    }
}
