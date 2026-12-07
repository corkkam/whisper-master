import SwiftUI

/// A task state as a shape and a colour, never a colour alone: a ring while it runs, a triangle
/// when it waits for you, a check, a dash, a cross and a square. On ink or on paper.
struct CrewStateGlyph: View {
    enum Kind: Equatable { case ready, running, waiting, changed, noChange, error, stopped }

    let kind: Kind
    var dark = false
    var size: CGFloat = 12

    static func kind(for state: CrewTask.State) -> Kind {
        switch state {
        case .waiting: return .waiting
        case .changed: return .changed
        case .noChange: return .noChange
        case .blocked, .error: return .error
        case .stopped: return .stopped
        }
    }

    /// The state colours are the faces' (`Theme.AgentFace`), so a state reads the same on a face
    /// and in a list. The paper cut of the machine colour is the signal ink.
    static func color(_ kind: Kind, dark: Bool) -> Color {
        switch kind {
        case .ready, .running: return dark ? CrewInk.machine : Theme.accent2
        case .waiting: return Theme.AgentFace.waiting(dark: dark)
        case .changed: return Theme.AgentFace.done(dark: dark)
        case .noChange: return dark ? CrewInk.tertiary : Theme.textTertiary
        case .error: return Theme.AgentFace.error(dark: dark)
        case .stopped: return Theme.AgentFace.budget(dark: dark)
        }
    }

    var body: some View {
        Canvas { context, canvas in
            let box = CGRect(origin: .zero, size: canvas).insetBy(dx: 1.5, dy: 1.5)
            let color = Self.color(kind, dark: dark)
            let style = StrokeStyle(lineWidth: max(1.5, size / 8), lineCap: .round, lineJoin: .round)
            var path = Path()
            switch kind {
            case .ready:
                context.fill(Path(ellipseIn: box.insetBy(dx: box.width * 0.22, dy: box.height * 0.22)), with: .color(color))
                return
            case .running:
                path.addEllipse(in: box)
            case .waiting:
                path.move(to: CGPoint(x: box.midX, y: box.minY))
                path.addLine(to: CGPoint(x: box.maxX, y: box.maxY))
                path.addLine(to: CGPoint(x: box.minX, y: box.maxY))
                path.closeSubpath()
            case .changed:
                path.move(to: CGPoint(x: box.minX, y: box.midY))
                path.addLine(to: CGPoint(x: box.minX + box.width * 0.38, y: box.maxY - box.height * 0.1))
                path.addLine(to: CGPoint(x: box.maxX, y: box.minY + box.height * 0.1))
            case .noChange:
                path.move(to: CGPoint(x: box.minX, y: box.midY))
                path.addLine(to: CGPoint(x: box.maxX, y: box.midY))
            case .error:
                path.move(to: CGPoint(x: box.minX, y: box.minY))
                path.addLine(to: CGPoint(x: box.maxX, y: box.maxY))
                path.move(to: CGPoint(x: box.maxX, y: box.minY))
                path.addLine(to: CGPoint(x: box.minX, y: box.maxY))
            case .stopped:
                path.addRoundedRect(in: box, cornerSize: CGSize(width: 2, height: 2))
            }
            context.stroke(path, with: .color(color), style: style)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

extension CrewTask.State {
    var words: String {
        switch self {
        case .waiting: return "Waiting for you"
        case .changed: return "Changed"
        case .noChange: return "No change"
        case .blocked: return "Blocked"
        case .stopped: return "Stopped"
        case .error: return "Failed"
        }
    }
}

/// The task list's three groups. Pure, so a test pins it.
enum CrewTaskGroups {
    struct Group: Identifiable, Equatable {
        var title: String
        var tasks: [CrewTask]
        var id: String { title }
    }

    /// Needs you first, then the tasks of today, then the rest, each in the order it came in.
    static func group(_ tasks: [CrewTask], now: Date, calendar: Calendar = .current) -> [Group] {
        let waiting = tasks.filter(\.needsYou)
        let rest = tasks.filter { !$0.needsYou }
        let today = rest.filter { calendar.isDate($0.at, inSameDayAs: now) }
        let earlier = rest.filter { !calendar.isDate($0.at, inSameDayAs: now) }
        return [Group(title: "Needs you", tasks: waiting), Group(title: "Today", tasks: today),
                Group(title: "Earlier", tasks: earlier)].filter { !$0.tasks.isEmpty }
    }
}

/// The right column's first card: what needs the person, then today, then the rest. A click
/// puts a task on the Stage, and a second click puts it away. Past `maxHeight` the list scrolls, so up to
/// `CrewHistory.rowLimit` tasks do not push the Limits card off the page.
struct CrewTaskList: View {
    let console: CrewConsole
    /// While a run works the Stage shows the run, so a row has nothing to open.
    var locked = false

    @Environment(\.isSnapshot) private var isSnapshot

    static let maxHeight: CGFloat = 420

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Tasks")
            // The padding is also the pill's margin: at 8 pt the selected row's pill nearly touched the card's edge.
            SettingsCard(boxed: true, contentPadding: 14) {
                if console.tasks.isEmpty {
                    Text("No tasks yet. Give the Crew one and it shows here.")
                        .font(Typography.subheadline)
                        .foregroundStyle(Theme.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Theme.Space.md)
                } else if isSnapshot {
                    // `ImageRenderer` cannot draw a `ScrollView`.
                    groups.frame(maxHeight: Self.maxHeight, alignment: .top).fixedSize(horizontal: false, vertical: true).clipped()
                } else {
                    // `fixedSize`: the list is its own height up to the cap. Without it the card takes the room that a
                    // taller Stage leaves in the column, and the Tasks card grows beside it.
                    ScrollView { groups }.frame(maxHeight: Self.maxHeight).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var groups: some View {
        VStack(spacing: 0) {
            ForEach(CrewTaskGroups.group(console.tasks, now: Date())) { group in
                header(group)
                ForEach(group.tasks) { row($0) }
            }
        }
    }

    private func header(_ group: CrewTaskGroups.Group) -> some View {
        HStack(spacing: 6) {
            Text(group.title).monoLabel()
            Text("\(group.tasks.count)").font(Typography.monoSmall).monospacedDigit()
            Spacer(minLength: 0)
        }
        .foregroundStyle(group.title == "Needs you" ? Theme.warning : Theme.textTertiary)
        .padding(.horizontal, Theme.Space.md)
        .padding(.top, Theme.Space.md)
        .padding(.bottom, Theme.Space.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ task: CrewTask) -> some View {
        let selected = console.selectedTaskID == task.id
        let age = CrewInk.age(Date().timeIntervalSince(task.at))
        return Button { console.selectedTaskID = selected ? nil : task.id } label: {
            // The title has the whole line, the age and the cost sit under it.
            HStack(alignment: .top, spacing: Theme.Space.sm) {
                CrewStateGlyph(kind: CrewStateGlyph.kind(for: task.state)).padding(.top, 3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.title)
                        .font(Typography.bodyMedium)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: Theme.Space.sm) {
                        Text(age)
                        Text(CrewInk.money(task.costUSD))
                    }
                    .font(Typography.monoSmall)
                    .monospacedDigit()
                    .foregroundStyle(Theme.textTertiary)
                }
                Spacer(minLength: 0)
            }
        }
        .ghostButton(isFullWidth: true)
        .disabled(locked)
        .opacity(locked ? Theme.StateLayer.disabledContent + 0.2 : 1)
        .background {
            if selected { Capsule(style: .continuous).fill(Theme.Signal.soft) }
        }
        .accessibilityLabel("\(task.title), \(task.state.words), \(age == "now" ? "now" : age + " ago"), \(CrewInk.money(task.costUSD))")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}
