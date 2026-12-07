import AppKit
import SwiftUI

/// The Stage: the one ink panel of the Crew console. It shows the one state that matters, and one
/// action for it. The dotted grid, the constellation, the arc gauges and the mono readouts are the
/// look. The only things that move are the lead's face while a run works and the bloom's crossfade.
struct CrewStageView: View {
    let console: CrewConsole
    /// The faces of the project's crew (`CrewAgents.team`).
    let team: [AgentRailItem]
    /// The run this app started, and when it began.
    let running: CrewRuns.Run?
    let since: Date?
    /// The question a waiting run asks, for a plan whose file is not read yet.
    var question: String?
    /// Where the typing goes. The note takes it while a plan waits.
    let field: FocusState<CrewFocus?>.Binding
    /// Puts a task's text in the composer, for the person to edit.
    var runAgain: (String) -> Void = { _ in }
    /// The whole plan shows or not. A plan drawn open at the start is what the snapshot renderer asks for.
    @State private var open: Bool

    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(console: CrewConsole, team: [AgentRailItem], running: CrewRuns.Run?, since: Date?, question: String? = nil,
         field: FocusState<CrewFocus?>.Binding, planOpenAtStart: Bool = false,
         runAgain: @escaping (String) -> Void = { _ in }) {
        self.console = console
        self.team = team
        self.running = running
        self.since = since
        self.question = question
        self.field = field
        self.runAgain = runAgain
        _open = State(initialValue: planOpenAtStart)
    }

    private var lead: String? { team.first { $0.identity.role == .lead }?.identity.name }
    private var leadName: String { lead ?? "The Crew" }

    var body: some View {
        CrewStageShell(bloom: bloom, focus: focus) {
            content
        }
        .animation(Theme.Motion.respecting(reduceMotion, Theme.Motion.fade), value: console.stage)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(stateWord)
    }

    /// The words that the Stage reads out first.
    private var stateWord: String {
        if console.isStopped { return "Stopped" }
        switch console.stage {
        case .setup: return "Not set up"
        case .idle: return "Ready"
        case .running: return "Working"
        case .external: return "Working, started in a terminal"
        case .deciding: return "Waiting for your approval"
        case .finished(let task): return task.state.words
        }
    }

    private var bloom: Color? {
        if console.isStopped { return nil }
        switch console.stage {
        case .running, .external: return CrewInk.machine
        case .deciding: return CrewInk.warning
        case .finished(let task): return task.state == .error || task.state == .blocked ? CrewInk.danger : nil
        case .setup, .idle: return nil
        }
    }

    /// Where the light and the grid come from: the thing that raised the state. A plan or an answer
    /// has its state glyph and title at the top left, and the stages with faces in a ring have the lead
    /// at the middle.
    private var focus: UnitPoint {
        if console.isStopped { return UnitPoint(x: 0.5, y: 0.25) }
        switch console.stage {
        case .deciding, .finished: return UnitPoint(x: 0.12, y: 0.08)
        default: return compact ? UnitPoint(x: 0.5, y: 0.25) : UnitPoint(x: 0.5, y: 0.45)
        }
    }

    /// The stages that read text show the faces in one row.
    private var compact: Bool {
        if console.isStopped { return true }
        switch console.stage {
        case .deciding, .finished: return true
        default: return false
        }
    }

    @ViewBuilder private var content: some View {
        if console.isStopped {
            stopped
        } else {
            switch console.stage {
            case .setup: EmptyView()
            case .idle: idle
            case .running: working(external: false)
            case .external: working(external: true)
            case .deciding(let task): deciding(task)
            case .finished(let task): finished(task)
            }
        }
    }

    // MARK: Header

    private func header<Trailing: View>(
        _ kind: CrewStateGlyph.Kind, word: String, title: String, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                CrewStateGlyph(kind: kind, dark: true, size: 13)
                Text(word).monoLabel().foregroundStyle(CrewStateGlyph.color(kind, dark: true)).lineLimit(1)
                Text(title)
                    .font(Typography.title)
                    .tracking(Typography.titleTracking)
                    .foregroundStyle(CrewInk.text)
                    .lineLimit(1)
                    .layoutPriority(-1)
                Spacer(minLength: 12)
                trailing()
            }
            Rectangle().fill(CrewInk.hairline).frame(height: 1)
        }
    }

    private func header(_ kind: CrewStateGlyph.Kind, word: String, title: String) -> some View {
        header(kind, word: word, title: title) { EmptyView() }
    }

    private func readout(_ text: String) -> some View {
        Text(text).font(Typography.monoSmall).monospacedDigit().foregroundStyle(CrewInk.tertiary).lineLimit(1)
    }

    // MARK: Ready

    private var idle: some View {
        VStack(alignment: .leading, spacing: 18) {
            header(.ready, word: "Ready", title: "\(leadName) is ready") {
                if let project = console.project { readout(AgentSession.repoName(fromPath: project)) }
            }
            CrewConstellation(items: team)
            gauges
            lastLine
        }
    }

    /// Some gauge shows a tick: a window has a reading to hold it against.
    private var ticked: Bool {
        [console.budget?.fiveHour, console.budget?.sevenDay].contains { $0?.reading != nil && $0?.limitPct != nil }
    }

    private var gauges: some View {
        VStack(alignment: .leading, spacing: 12) {
            Rectangle().fill(CrewInk.hairline).frame(height: 1)
            HStack(alignment: .center, spacing: 28) {
                gauge("5H", words: "Five-hour window", console.budget?.fiveHour)
                gauge("Week", words: "Weekly window", console.budget?.sevenDay)
                Spacer(minLength: 0)
                today
            }
            Text(ticked ? "The tick marks the ceiling. Ceilings bind unattended runs." : "Ceilings bind unattended runs.")
                .font(Typography.caption)
                .foregroundStyle(CrewInk.tertiary)
        }
    }

    private func gauge(_ label: String, words: String, _ window: CrewBudget.Window?) -> some View {
        let reading = window?.reading
        let ceiling = window?.limitPct
        let over = reading.flatMap { value in ceiling.map { value > $0 } } ?? false
        let age = window?.ageSeconds
        let caption: String = reading != nil
            ? (ceiling.map { "ceil \(CrewInk.percent($0))" } ?? "")
            : (age.map { CrewInk.age($0, precise: true) + " old" } ?? "")
        let spoken = reading.map { value in
            words + ", \(CrewInk.percent(value)) percent" + (ceiling.map { ", ceiling \(CrewInk.percent($0))" } ?? "")
                + (age.map { ", read " + CrewInk.age($0) + " ago" } ?? "")
        } ?? words + ", no reading"
        return HStack(spacing: 12) {
            ArcGauge(
                progress: (reading ?? 0) / 100, track: CrewInk.hairline, fill: over ? CrewInk.warning : CrewInk.machine,
                tick: ceiling.map { $0 / 100 }, tickColor: CrewInk.text, unknown: reading == nil,
                unknownTrack: CrewInk.tertiary)
                .frame(width: 84, height: 46)
            VStack(alignment: .leading, spacing: 2) {
                Text(label).monoLabel().foregroundStyle(CrewInk.tertiary)
                if let reading {
                    Text("\(CrewInk.percent(reading))%")
                        .font(Typography.title)
                        .tracking(Typography.titleTracking)
                        .monospacedDigit()
                        .foregroundStyle(CrewInk.text)
                } else {
                    Text("No reading").font(Typography.bodyMedium).foregroundStyle(CrewInk.secondary)
                }
                Text(caption).font(Typography.monoSmall).textCase(.uppercase).foregroundStyle(CrewInk.tertiary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    @ViewBuilder private var today: some View {
        if let spent = console.budget?.today?.spentUSD {
            let age = console.budget?.fiveHour?.ageSeconds ?? console.budget?.sevenDay?.ageSeconds
            VStack(alignment: .trailing, spacing: 3) {
                Text("Today").monoLabel().foregroundStyle(CrewInk.tertiary)
                Text(CrewInk.money(spent) + (console.budget?.today?.capUSD.map { " of " + CrewInk.money($0) } ?? ""))
                    .font(Typography.bodyMedium)
                    .monospacedDigit()
                    .foregroundStyle(CrewInk.text)
                if let age {
                    Text(age < 60 ? "Read now" : "Read " + CrewInk.age(age, precise: true) + " ago")
                        .font(Typography.monoSmall).textCase(.uppercase).foregroundStyle(CrewInk.tertiary)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    /// The plans that wait for the person, else the newest task that is over: "Changed 3 files ·
    /// PR #101 · 2 d ago". When nothing ran yet, what the last run said.
    @ViewBuilder private var lastLine: some View {
        if let waiting = console.needsYou.first {
            let count = console.needsYou.count
            HStack(spacing: 12) {
                CrewStateGlyph(kind: .waiting, dark: true, size: 12)
                Text(count == 1 ? "A plan waits for you" : "\(count) plans wait for you")
                    .font(Typography.subheadline)
                    .foregroundStyle(CrewInk.warning)
                Spacer(minLength: 0)
                Button("Review") { console.selectedTaskID = waiting.id }.outlinedButton()
            }
        } else if let last = console.tasks.first(where: { $0.state != .waiting }) {
            HStack(spacing: 12) {
                Text("Last").monoLabel().foregroundStyle(CrewInk.tertiary)
                Text(Self.summary(last, now: Date())).font(Typography.subheadline).foregroundStyle(CrewInk.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Button("Review") { console.selectedTaskID = last.id }.outlinedButton()
            }
        } else if let text = console.runNotice {
            Text(text).font(Typography.subheadline).foregroundStyle(CrewInk.secondary).lineLimit(3)
        }
    }

    static func summary(_ task: CrewTask, now: Date) -> String {
        var parts = [task.state.words]
        if task.state == .changed, let count = task.record?.files?.count, count > 0 {
            parts[0] += count == 1 ? " 1 file" : " \(count) files"
        }
        if let link = task.record?.pr { parts.append(CrewInk.pullNumber(link).map { "PR #" + $0 } ?? "PR") }
        let age = CrewInk.age(now.timeIntervalSince(task.at))
        parts.append(age == "now" ? "just now" : age + " ago")
        return parts.joined(separator: " \u{B7} ")
    }

    // MARK: Working

    private func working(external: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if external {
                header(.running, word: "Started in a terminal", title: "\(leadName) is working") {
                    Button("Stop all runs") { console.stopAll() }.secondaryButton()
                }
            } else {
                header(.running, word: "Working", title: leadName) {
                    HStack(spacing: 14) {
                        elapsed
                        Button("Stop this run") { console.stopRun() }
                            .secondaryButton()
                            .keyboardShortcut(".", modifiers: .command)
                            .overlay(Capsule(style: .continuous).strokeBorder(CrewInk.danger.opacity(0.55), lineWidth: 1)
                                .allowsHitTesting(false))
                    }
                }
                if let task = running?.task {
                    Text("\u{201C}\(task)\u{201D}")
                        .font(Typography.body)
                        .foregroundStyle(CrewInk.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            CrewConstellation(items: team, running: true)
            traceStrip(external: external)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("Now: \(leadName) \(CrewConstellationLayout.now(team))")
                    .font(Typography.subheadline)
                    .foregroundStyle(CrewInk.secondary)
                Spacer(minLength: 0)
                lastEvent
            }
            tallyStrip(known: !external)
            if !external, let line = console.depthSummary {
                Text(line).font(Typography.monoSmall).tracking(1).textCase(.uppercase)
                    .foregroundStyle(CrewInk.tertiary).lineLimit(1)
            }
        }
    }

    @ViewBuilder private var elapsed: some View {
        if let since {
            if isSnapshot {
                readout("2:41")
            } else {
                Text(since, style: .timer)
                    .font(Typography.monoSmall).monospacedDigit().foregroundStyle(CrewInk.tertiary)
                    .fixedSize()
            }
        }
    }

    /// What the run did, in time. A run that this app started shows its own trace only: until its
    /// `run.start` is read, the trace is the last run's, so it stays hidden.
    @ViewBuilder private func traceStrip(external: Bool) -> some View {
        let trace = console.trace
        let mine = external || since.map { trace.belongs(toRunStartedAt: $0) } ?? false
        if mine, trace.axis != nil {
            CrewTraceStrip(trace: trace, team: team, external: external)
        }
    }

    /// How long ago the newest event of the project came. It states a fact and never says "hung": a long
    /// turn of thinking writes no event.
    @ViewBuilder private var lastEvent: some View {
        if let last = console.trace.lastAt {
            HStack(spacing: 6) {
                Text("Last event").monoLabel().foregroundStyle(CrewInk.tertiary)
                if isSnapshot {
                    readout("0:07")
                } else {
                    Text(last, style: .timer)
                        .font(Typography.monoSmall).monospacedDigit().foregroundStyle(CrewInk.tertiary)
                        .fixedSize()
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    /// `crew run --quiet` prints no progress, so this count stands in for it. A run that a terminal
    /// started has no count the app can trust while all four are 0, so they show a dash.
    private func tallyStrip(known: Bool) -> some View {
        let tally = console.tally
        let unread = !known && tally.edits + tally.tests + tally.huddles + tally.blocked == 0
        let cells = Self.tallyCells(tally)
        return HStack(alignment: .top, spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.offset) { index, cell in
                if index > 0 { Rectangle().fill(CrewInk.hairline).frame(width: 1, height: 38) }
                count(cell.label, cell.count, alert: cell.alert, kind: cell.kind, unread: unread)
                    .padding(.leading, index > 0 ? 16 : 0)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(unread ? "No count for a run from a terminal"
            : cells.map { "\($0.count) \($0.label.lowercased())" }.joined(separator: ", "))
    }

    /// The four counts with a label that agrees with each number: "1 Test", "2 Tests". Blocked stays as it is.
    /// Each carries the shape of its mark in the strip, so the counters are its legend.
    static func tallyCells(_ tally: CrewRunTally) -> [(label: String, count: Int, alert: Bool, kind: CrewTrace.Kind)] {
        func cell(_ one: String, _ many: String, _ count: Int, _ kind: CrewTrace.Kind,
                  alert: Bool = false) -> (label: String, count: Int, alert: Bool, kind: CrewTrace.Kind) {
            (count == 1 ? one : many, count, alert, kind)
        }
        return [cell("Edit", "Edits", tally.edits, .edit), cell("Test", "Tests", tally.tests, .test),
                cell("Huddle", "Huddles", tally.huddles, .huddle),
                cell("Blocked", "Blocked", tally.blocked, .blocked, alert: true)]
    }

    private func count(_ label: String, _ value: Int, alert: Bool, kind: CrewTrace.Kind, unread: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(unread ? "\u{2014}" : "\(value)")
                .font(Typography.metric)
                .tracking(Typography.metricTracking)
                .monospacedDigit()
                .foregroundStyle(value == 0 || unread ? CrewInk.tertiary : (alert ? CrewInk.danger : CrewInk.text))
            HStack(spacing: 6) {
                CrewMarkGlyph(kind: kind)
                Text(label).monoLabel().foregroundStyle(CrewInk.tertiary)
            }
        }
    }

    // MARK: Waiting for a decision

    /// The order is the order of the decision: the plan in rows, the question, the note, the two buttons, and
    /// only then the whole plan. Nothing above the buttons grows when the plan opens.
    private func deciding(_ task: CrewTask) -> some View {
        let days = Int(Date().timeIntervalSince(task.at) / 86400)
        let cap = console.taskCap?.value
        let spent = task.costUSD > 0
            ? "Spent \(CrewInk.money(task.costUSD))" + (cap.map { " of " + CrewInk.money($0) } ?? "") + " on this task. "
            : ""
        let old = days >= 1 ? "The plan is \(days) day\(days == 1 ? "" : "s") old. " : ""
        let noPlan = task.plan == nil && question == nil
        let blocked = CrewConsole.approveBlocked(held: console.heldPlanID, shown: task.id)
        let pager = CrewConsole.pager(needsYou: console.needsYou, shown: task.id)
        return VStack(alignment: .leading, spacing: 16) {
            header(.waiting, word: "Asks", title: "\(leadName) has a plan") {
                HStack(spacing: 12) {
                    if let pager { pagerControls(pager) }
                    readout("waiting " + CrewInk.age(Date().timeIntervalSince(task.at)))
                }
            }
            CrewConstellation(items: team, compact: true, advisers: task.plan?.advisers ?? [])
            CrewPlanSummary(plan: task.plan, title: task.title, question: question, expanded: open)
            noteField(task)
            Text(spent + old + "Approve starts a second run.")
                .font(Typography.caption)
                .foregroundStyle(CrewInk.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            if let notice = console.notice {
                Text(notice).font(Typography.caption).foregroundStyle(CrewInk.danger)
            }
            HStack(spacing: 12) {
                Button("Approve and continue") {
                    console.approve(note: console.drafts.note(for: task.id), taskID: task.id)
                }
                .primaryButton()
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(noPlan || blocked)
                Button("Not now") { console.notNow() }.textButton()
                if blocked {
                    Text(CrewConsole.approveHeldFirst).font(Typography.caption).foregroundStyle(CrewInk.warning)
                } else if noPlan {
                    Text(CrewConsole.noPlan).font(Typography.caption).foregroundStyle(CrewInk.tertiary)
                }
            }
            if let plan = task.plan { CrewPlanDetails(plan: plan, open: $open) }
        }
    }

    /// "1 of 2" and two chevrons that put the other plans that wait on the Stage.
    private func pagerControls(_ pager: CrewConsole.Pager) -> some View {
        HStack(spacing: 4) {
            Button { if let id = pager.previous { console.selectedTaskID = id } } label: {
                Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
            }
            .iconButton(size: 24, tooltip: "Previous plan")
            .disabled(pager.previous == nil)
            .accessibilityLabel("Previous plan")
            readout(pager.words)
            Button { if let id = pager.next { console.selectedTaskID = id } } label: {
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
            }
            .iconButton(size: 24, tooltip: "Next plan")
            .disabled(pager.next == nil)
            .accessibilityLabel("Next plan")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Plan " + pager.words)
    }

    /// The note that goes with Approve. It is focused when the plan appears and its note is empty, and Command-Return
    /// there approves. It answers this plan only (`CrewDraft.note(for:)`): another plan shows an empty note.
    private func noteField(_ task: CrewTask) -> some View {
        let placeholder = "Add a note that goes with your approval."
        let note = Binding(get: { console.drafts.note(for: task.id) }, set: { console.drafts.setNote($0, for: task.id) })
        return CrewPlanSummary.row("Note") {
            Group {
                if isSnapshot {
                    Text(note.wrappedValue.isEmpty ? placeholder : note.wrappedValue)
                        .foregroundStyle(note.wrappedValue.isEmpty ? CrewInk.tertiary : CrewInk.text)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                } else {
                    TextField("", text: note, prompt: Text(placeholder).foregroundStyle(CrewInk.tertiary), axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...3)
                        .foregroundStyle(CrewInk.text)
                        .tint(CrewInk.person)
                        .focused(field, equals: .note)
                        .accessibilityLabel("Note for the plan")
                }
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous).fill(CrewInk.control))
        }
    }

    // MARK: Done

    /// The word and the headline of a task that is over. A run that a guard cut at its cap is not a
    /// failure, and does not read as one. A change names its files only when the record lists some.
    static func words(_ task: CrewTask) -> (word: String, headline: String) {
        switch task.state {
        case .changed:
            let count = task.record?.files?.count ?? 0
            return ("Done", count > 0 ? "Changed \(count) file\(count == 1 ? "" : "s")" : "Changed")
        case .noChange: return ("Done", "No change")
        case .blocked: return ("Blocked", "The run is blocked")
        case .stopped:
            let cap = task.outcome == "budget" || task.outcome == "window"
            return ("Stopped", cap ? "Stopped at the cap" : "The run was stopped")
        case .error: return ("Failed", "The run failed")
        case .waiting: return ("Asks", "A plan waits")
        }
    }

    /// The answer as the card reads it: the first sentence is the headline, as on the notch, and the rest is the
    /// body. A first sentence that is not one plain line, or that is longer than `headlineLimit`, is no
    /// headline: a slab of title type is not one, so the whole answer is the body.
    static func verdict(_ answer: String) -> (headline: String?, body: String?) {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return (nil, nil) }
        let (lead, rest) = AgentReplyDocument.firstSentence(text)
        guard lead.count <= headlineLimit, !lead.contains("\n") else { return (nil, text) }
        return (lead, rest)
    }

    static let headlineLimit = 200

    private func finished(_ task: CrewTask) -> some View {
        let words = Self.words(task)
        let kind = CrewStateGlyph.kind(for: task.state)
        let answer = console.answerText(for: task)
        let verdict = answer.map(Self.verdict) ?? (nil, nil)
        let ended = task.state == .changed || task.state == .noChange
        return VStack(alignment: .leading, spacing: 14) {
            header(kind, word: words.word, title: words.headline) { meta(task) }
            Text(task.title)
                .font(Typography.subheadline)
                .foregroundStyle(CrewInk.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            CrewConstellation(items: team, compact: true)
            if verdict.0 != nil || verdict.1 != nil {
                VStack(alignment: .leading, spacing: 8) {
                    if let headline = verdict.0 {
                        Text(headline)
                            .font(Typography.title)
                            .tracking(Typography.titleTracking)
                            .foregroundStyle(CrewInk.text)
                            .lineLimit(3)
                    }
                    if let body = verdict.1 {
                        Text(body).font(Typography.body).foregroundStyle(CrewInk.text).lineLimit(4)
                    }
                }
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 14)
                .overlay(alignment: .leading) { Rectangle().fill(CrewInk.machine.opacity(0.5)).frame(width: 2) }
            } else {
                Text("No record of this run is on disk.").font(Typography.subheadline).foregroundStyle(CrewInk.tertiary)
            }
            if task.record?.branch != nil || task.record?.pr != nil {
                HStack(spacing: 8) {
                    if let branch = task.record?.branch { CopyChip(branch) }
                    if let link = task.record?.pr { OnInkChip(CrewInk.pullNumber(link).map { "PR #" + $0 } ?? "PR", tint: CrewInk.machine) }
                    Spacer(minLength: 0)
                }
            }
            if let files = task.record?.files, !files.isEmpty { fileList(files, untracked: task.record?.untracked ?? 0) }
            HStack(spacing: 8) {
                if !ended { Button("Run again") { runAgain(task.record?.task ?? task.title) }.outlinedButton() }
                if let link = task.record?.pr, CrewRunRecord.isPullRequest(link), let url = URL(string: link) {
                    Button("Open pull request") { NSWorkspace.shared.open(url) }.outlinedButton()
                        .nativeTooltip(url.host)
                }
                if ended { Button("Follow up") { runAgain(CrewDraft.followUp(for: task)) }.textButton() }
                if let answer, !answer.isEmpty {
                    Button("Copy answer") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(answer, forType: .string)
                    }.textButton()
                }
                Spacer(minLength: 0)
            }
            if let notice = console.notice { Text(notice).font(Typography.caption).foregroundStyle(CrewInk.danger) }
        }
    }

    /// "$1.24 · 4:17 · 5H +4". The window change shows only when the row has both readings.
    private func meta(_ task: CrewTask) -> some View {
        var parts = [CrewInk.money(task.costUSD)]
        if let ms = task.durationMs { parts.append(CrewInk.clock(ms: ms)) }
        if let delta = task.fiveHourDelta {
            parts.append(delta < 0 ? "5H reset" : "5H +\(CrewInk.percent(delta))")
        }
        return readout(parts.joined(separator: " \u{B7} "))
    }

    private func fileList(_ files: [CrewRunRecord.File], untracked: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Text("Files").monoLabel().foregroundStyle(CrewInk.tertiary)
                Text("\(files.count)").font(Typography.monoSmall).foregroundStyle(CrewInk.secondary)
                if untracked > 0 { OnInkChip("+\(untracked) new") }
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                ForEach(Array(files.prefix(4).enumerated()), id: \.offset) { _, file in
                    GridRow {
                        Text((file.path as NSString).lastPathComponent).foregroundStyle(CrewInk.secondary).lineLimit(1)
                        Text("+\(file.added)").foregroundStyle(file.added == 0 ? CrewInk.tertiary : CrewInk.good)
                            .gridColumnAlignment(.trailing)
                        Text("\u{2212}\(file.removed)").foregroundStyle(file.removed == 0 ? CrewInk.tertiary : CrewInk.danger)
                            .gridColumnAlignment(.trailing)
                    }
                }
            }
            .font(Typography.monoSmall)
            .monospacedDigit()
            if files.count > 4 { Text("+\(files.count - 4) more").font(Typography.monoSmall).foregroundStyle(CrewInk.tertiary) }
        }
    }

    // MARK: Stopped

    /// A STOP that this app wrote has one primary Resume. A STOP that it did not write (the kit, a terminal, a
    /// guard) has none: the app would lift it with no person check and no ledger row. The Stage says who and when,
    /// and copies the command for Terminal.
    static let appStopCaption = "The faces are asleep and the links are off. The task box is locked until you resume."
    static let foreignStopCaption = "The faces are asleep and the links are off. Paste the command in Terminal to resume."

    private var stopped: some View {
        VStack(alignment: .leading, spacing: 16) {
            header(.stopped, word: "Stopped", title: "Every Crew run is stopped.") {
                if console.stoppedByApp {
                    Button("Resume") { console.resume() }
                        .primaryButton()
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
            CrewConstellation(items: team, asleep: true, compact: true)
            if !console.stoppedByApp {
                HStack(spacing: 12) {
                    Text((console.stopInfo ?? CrewStop(at: nil, word: "", byApp: false)).summary(now: AppClock.now))
                        .font(Typography.monoSmall)
                        .foregroundStyle(CrewInk.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    CrewCopyButton(title: "Copy resume command", text: console.resumeCommand)
                }
            }
            Text(console.stoppedByApp ? Self.appStopCaption : Self.foreignStopCaption)
                .font(Typography.caption)
                .foregroundStyle(CrewInk.tertiary)
        }
    }
}

/// The ink shell: a continuous rounded rectangle on the notch's surface, the dotted grid, the
/// bloom, the glass sheen and a hairline. `.onDarkSurface()` goes here, once, so the button ladder
/// inside it flips onto the ink tokens.
private struct CrewStageShell<Content: View>: View {
    let bloom: Color?
    let focus: UnitPoint
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous)
        content
            .padding(.horizontal, 18)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                ZStack {
                    shape.fill(CrewInk.surface)
                    CrewDotGrid(focus: focus)
                    CrewStageBloom(tint: bloom, focus: focus)
                    shape.fill(CrewInk.sheen)
                    CrewCornerBrackets()
                }
                .clipShape(shape)
            }
            .overlay { shape.strokeBorder(CrewInk.hairline, lineWidth: 1) }
            .shadow(color: Theme.shadowCard.color, radius: Theme.shadowCard.radius, x: 0, y: Theme.shadowCard.y)
            .onDarkSurface()
    }
}

/// A branch name on ink. A click copies it and the chip says so for a moment. The name was checked when the
/// record was read (`CrewRunRecord.safeBranch`), so it is safe to paste into a shell.
private struct CopyChip: View {
    let name: String
    @State private var copied = false

    init(_ name: String) { self.name = name }

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(name, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 9, weight: .semibold))
                Text(copied ? "Copied" : name).lineLimit(1)
            }
            .font(Typography.monoSmall)
            .foregroundStyle(copied ? CrewInk.good : CrewInk.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule(style: .continuous).fill(CrewInk.control))
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .nativeTooltip("Copy branch name")
        .accessibilityLabel("Copy branch name \(name)")
    }
}
