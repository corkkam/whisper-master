import SwiftUI

extension CrewTrace.Kind {
    /// The ink of a mark: the machine, a pass, a huddle, a stop. Never ember, which means the person. A
    /// mark carries its meaning in its shape first and its colour second.
    var ink: Color {
        switch self {
        case .edit: return CrewInk.machine
        case .test: return CrewInk.good
        case .huddle: return CrewInk.warning
        case .read: return CrewInk.tertiary
        case .blocked: return CrewInk.danger
        }
    }
}

/// The five shapes, drawn the same in the strip and beside each counter (its legend). An edit is a bar, a
/// test a diamond, a huddle a ring, a blocked call a cross, a read a short line.
enum CrewMarkShape {
    static func draw(_ kind: CrewTrace.Kind, in context: GraphicsContext, at p: CGPoint) {
        let ink = kind.ink
        switch kind {
        case .edit:
            context.fill(Path(roundedRect: CGRect(x: p.x - 1, y: p.y - 5, width: 2, height: 10), cornerRadius: 1),
                         with: .color(ink))
        case .test:
            var diamond = Path()
            diamond.move(to: CGPoint(x: p.x, y: p.y - 4.5))
            diamond.addLine(to: CGPoint(x: p.x + 4.5, y: p.y))
            diamond.addLine(to: CGPoint(x: p.x, y: p.y + 4.5))
            diamond.addLine(to: CGPoint(x: p.x - 4.5, y: p.y))
            diamond.closeSubpath()
            context.fill(diamond, with: .color(ink))
        case .huddle:
            context.stroke(Path(ellipseIn: CGRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9)),
                           with: .color(ink), lineWidth: 1.4)
        case .blocked:
            var cross = Path()
            cross.move(to: CGPoint(x: p.x - 4, y: p.y - 4))
            cross.addLine(to: CGPoint(x: p.x + 4, y: p.y + 4))
            cross.move(to: CGPoint(x: p.x - 4, y: p.y + 4))
            cross.addLine(to: CGPoint(x: p.x + 4, y: p.y - 4))
            context.stroke(cross, with: .color(ink), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
        case .read:
            drawRead(in: context, from: p.x - 4, to: p.x + 4, y: p.y)
        }
    }

    /// A read is a faint line from its first event to its last, and never shorter than a dot.
    static func drawRead(in context: GraphicsContext, from: CGFloat, to: CGFloat, y: CGFloat) {
        var line = Path()
        line.move(to: CGPoint(x: from, y: y))
        line.addLine(to: CGPoint(x: max(to, from + 3), y: y))
        context.stroke(line, with: .color(CrewTrace.Kind.read.ink.opacity(0.55)),
                       style: StrokeStyle(lineWidth: 1, lineCap: .round))
    }
}

/// One mark, small, for a legend.
struct CrewMarkGlyph: View {
    let kind: CrewTrace.Kind

    var body: some View {
        Canvas { context, size in
            CrewMarkShape.draw(kind, in: context, at: CGPoint(x: size.width / 2, y: size.height / 2))
        }
        .frame(width: 12, height: 12)
        .accessibilityHidden(true)
    }
}

/// What the run did, in time: one lane for each agent, one `Canvas`, and no clock. The lead has the first
/// lane, then each agent that did something, in the order of its first mark, so a lane never moves. At
/// most six lanes show, and a chip counts the rest. The axis starts at the run's start and is five minutes
/// long or more, with a hairline at each minute (fewer than 41 in all) and one still line at the last mark. A new event moves it,
/// and nothing else does.
///
/// The marks hold no path and no text (`CrewTrace`), so the strip cannot show what an agent changed. It
/// shows that it did, and when.
struct CrewTraceStrip: View {
    let trace: CrewTrace
    /// The faces of the crew, for the names and the lead.
    let team: [AgentRailItem]
    /// A run that a terminal started: the trace is the project's, not one run's that this app made.
    var external = false

    static let laneHeight: CGFloat = 12
    static let laneGap: CGFloat = 6
    /// The room for a name, at most 8 characters of mono type.
    static let labelWidth: CGFloat = 60

    static func height(lanes: Int) -> CGFloat {
        let count = CGFloat(max(1, lanes))
        return count * laneHeight + (count - 1) * laneGap
    }

    /// One hairline for each minute, and no more than 40 of them: a run of hours would draw a solid band.
    static func hairlineStep(length: TimeInterval) -> TimeInterval {
        max(60, (length / 40 / 60).rounded(.up) * 60)
    }

    /// The agent id of a face: the part of its key after the project.
    static func agent(_ item: AgentRailItem) -> String {
        item.id.split(separator: "/").last.map(String.init) ?? item.id
    }

    private var lead: String? { team.first { $0.identity.role == .lead }.map(Self.agent) }

    private func name(_ agent: String) -> String {
        team.first { Self.agent($0) == agent }?.identity.shortName ?? (agent.count <= 8 ? agent : String(agent.prefix(7)) + "\u{2026}")
    }

    private var spoken: String {
        let names = Dictionary(team.map { (Self.agent($0), $0.identity.name) }, uniquingKeysWith: { first, _ in first })
        return trace.spoken(lead: lead, names: names)
    }

    var body: some View {
        let lanes = trace.lanes(lead: lead)
        let words = [external ? "this project" : nil, trace.isCut ? "older not shown" : nil].compactMap { $0 }
        VStack(alignment: .leading, spacing: 8) {
            Canvas { context, size in draw(context, size, lanes: lanes.agents) }
                .frame(height: Self.height(lanes: lanes.agents.count))
                .accessibilityHidden(true)
            if !words.isEmpty || lanes.more > 0 {
                HStack(spacing: 8) {
                    Text(words.joined(separator: " \u{B7} "))
                        .font(Typography.monoSmall)
                        .foregroundStyle(CrewInk.tertiary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if lanes.more > 0 { OnInkChip("+\(lanes.more)") }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize, lanes: [String]) {
        guard let axis = trace.axis else { return }
        let left = Self.labelWidth + 8
        let width = max(1, size.width - left - 6)
        func x(_ date: Date) -> CGFloat {
            left + CGFloat(min(max(date.timeIntervalSince(axis.from) / axis.length, 0), 1)) * width
        }
        var minutes = Path()
        var second = 0.0
        let step = Self.hairlineStep(length: axis.length)
        while second <= axis.length {
            let line = x(axis.from.addingTimeInterval(second))
            minutes.move(to: CGPoint(x: line, y: 0))
            minutes.addLine(to: CGPoint(x: line, y: size.height))
            second += step
        }
        context.stroke(minutes, with: .color(CrewInk.hairline), lineWidth: 1)
        if let last = trace.marks.map(\.to).max() {
            var still = Path()
            still.move(to: CGPoint(x: x(last), y: 0))
            still.addLine(to: CGPoint(x: x(last), y: size.height))
            context.stroke(still, with: .color(CrewInk.tertiary), lineWidth: 1)
        }
        for (row, agent) in lanes.enumerated() {
            let y = CGFloat(row) * (Self.laneHeight + Self.laneGap) + Self.laneHeight / 2
            context.draw(
                Text(name(agent)).font(Typography.monoSmall).foregroundStyle(CrewInk.tertiary),
                at: CGPoint(x: 0, y: y), anchor: .leading)
            let own = trace.marks.filter { $0.agent == agent }
            // The faint reads first, so a bar or a diamond sits on top of them.
            for mark in own where mark.kind == .read {
                CrewMarkShape.drawRead(in: context, from: x(mark.at), to: x(mark.to), y: y)
            }
            for mark in own where mark.kind != .read {
                CrewMarkShape.draw(mark.kind, in: context, at: CGPoint(x: x(mark.at), y: y))
            }
        }
    }
}
