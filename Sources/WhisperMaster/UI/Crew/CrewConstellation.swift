import SwiftUI

/// Where the faces of the Crew go. Pure, so a test pins it: the lead at the middle, the others on
/// an ellipse, each moved by at most 6 pt by a hash of its id, so a face keeps its place across
/// launches and across a change of state.
enum CrewConstellationLayout {
    /// The lead and at most seven others show. The rest are "+N".
    static let nodeLimit = 8

    struct Shown: Equatable {
        var lead: AgentRailItem?
        /// In slot order: by id, so a change of state moves no face.
        var members: [AgentRailItem]
        var overflow: Int
    }

    /// The faces to draw. When there are too many, the ones that need a person come first
    /// (`AgentRail.ordered`), and the slots follow the ids of those that stay.
    static func shown(_ items: [AgentRailItem]) -> Shown {
        let ordered = AgentRail.ordered(items)
        guard let lead = ordered.first(where: { $0.identity.role == .lead }) ?? ordered.first else {
            return Shown(lead: nil, members: [], overflow: 0)
        }
        let others = ordered.filter { $0.id != lead.id }
        let kept = others.prefix(nodeLimit - 1)
        return Shown(lead: lead, members: kept.sorted { $0.id < $1.id }, overflow: others.count - kept.count)
    }

    /// The centre of the lead's face. A little above the middle, because its name sits below it.
    static func centre(in size: CGSize) -> CGPoint {
        CGPoint(x: size.width / 2, y: size.height / 2 - 12)
    }

    /// The two radii of the ring the others sit on.
    static func radii(in size: CGSize) -> (x: Double, y: Double) {
        (max(60, min(size.width / 2 - 60, 320)), max(36, min(size.height / 2 - 56, 120)))
    }

    /// How far a huddle link must stay from the face and the name of every face it does not join, and
    /// how far from the names of the two it does join, which it leaves from.
    static let huddleGap = 28.0
    static let nameGap = 4.0

    /// The box of a name: a gap of 8 pt under its face, then two lines of caps.
    static func nameBox(centre: CGPoint, face: CGFloat) -> CGRect {
        CGRect(x: centre.x - 36, y: centre.y + face / 2 + 8, width: 72, height: 28)
    }

    /// The box of a face and its name.
    static func keepOut(centre: CGPoint, face: CGFloat) -> CGRect {
        CGRect(x: centre.x - 36, y: centre.y - face / 2, width: 72, height: face + 36)
    }

    /// The least distance from the curve `a`, `control`, `b` to any of the boxes.
    static func nearest(_ a: CGPoint, _ control: CGPoint, _ b: CGPoint, to boxes: [CGRect]) -> Double {
        var least = Double.infinity
        for step in 0...32 {
            let t = Double(step) / 32
            let (u, uu, tt) = (1 - t, (1 - t) * (1 - t), t * t)
            let x = uu * a.x + 2 * u * t * control.x + tt * b.x
            let y = uu * a.y + 2 * u * t * control.y + tt * b.y
            for box in boxes {
                least = min(least, hypot(max(box.minX - x, 0, x - box.maxX), max(box.minY - y, 0, y - box.maxY)))
            }
        }
        return least
    }

    /// Whether the plan names this face as an adviser: by the agent id that its route holds ("pm") or by the name.
    static func isAdviser(_ item: AgentRailItem, in advisers: [String]) -> Bool {
        let agent = item.id.split(separator: "/").last.map(String.init) ?? item.id
        return advisers.contains {
            $0.caseInsensitiveCompare(agent) == .orderedSame || $0.caseInsensitiveCompare(item.identity.name) == .orderedSame
        }
    }

    /// The control point of the curve that joins two faces in one huddle. It bows away from the lead,
    /// by at most 84 pt and by less on a short chord. A pair across the ring has its midpoint at the
    /// lead, where "away" has no direction, so it bows along the chord's normal. It tries both signs of
    /// the normal, from a peak on the orbit down to a short bow, and keeps the first curve that stays
    /// `huddleGap` from every box in `others` (the faces that it does not join) and `nameGap` from the
    /// two `names` that it does join, else the one that comes nearest to that. `clearance` is how near
    /// the lead a midpoint may be before it counts as across.
    /// shortcut: with five or more faces besides the lead the ring has no room for such a curve, so
    /// the furthest one may still cross a face. Route the link round the ring if a crew grows so large.
    static func bowControl(
        from a: CGPoint, to b: CGPoint, middle: CGPoint, radii: (x: Double, y: Double), clearance: Double,
        avoiding others: [CGRect] = [], leavingNames names: [CGRect] = []
    ) -> CGPoint {
        let halfway = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        let (awayX, awayY) = (halfway.x - middle.x, halfway.y - middle.y)
        let away = hypot(awayX, awayY)
        let chord = hypot(b.x - a.x, b.y - a.y)
        if away < clearance {
            var (nx, ny) = (-(b.y - a.y) / max(chord, 1), (b.x - a.x) / max(chord, 1))
            if ny > 0 { (nx, ny) = (-nx, -ny) }
            var best = (control: CGPoint.zero, fit: -Double.infinity)
            for scale in [1.0, 0.8, 0.65, 0.5, 0.35] {
                for sign in [1.0, -1.0] {
                    let control = CGPoint(
                        x: middle.x + sign * scale * nx * radii.x * 2, y: middle.y + sign * scale * ny * radii.y * 2)
                    // 1 or more: both gaps are met.
                    let fit = min(nearest(a, control, b, to: others) / huddleGap, nearest(a, control, b, to: names) / nameGap)
                    if fit >= 1 { return control }
                    if fit > best.fit { best = (control, fit) }
                }
            }
            return best.control
        }
        let reach = min(84, 0.3 * chord)
        return CGPoint(x: halfway.x + awayX / away * reach, y: halfway.y + awayY / away * reach)
    }

    /// How far the name of a face above the lead must stay from the lead's face.
    static let leadGap = 4.0

    /// One centre for each id. An odd count starts at the top and an even count starts half a step
    /// round, so no face sits right under the lead where its name is. The ring has no room to spare at the
    /// top, so a face there that the jitter lowered is lifted until its name clears the lead's face. The
    /// ring keeps its size and the lift is less than the jitter.
    static func points(for ids: [String], in size: CGSize) -> [CGPoint] {
        guard !ids.isEmpty else { return [] }
        let middle = centre(in: size)
        let (radiusX, radiusY) = radii(in: size)
        let step = 360.0 / Double(ids.count)
        let start = ids.count == 1 ? 0 : (ids.count.isMultiple(of: 2) ? -90 + step / 2 : -90)
        return ids.enumerated().map { index, id in
            let angle = (start + step * Double(index)) * .pi / 180
            let hash = AgentFaceHash.fnv1a(id)
            let jitterX = (Double(hash & 0xff) / 255 - 0.5) * 12
            let jitterY = (Double((hash >> 8) & 0xff) / 255 - 0.5) * 12
            var point = CGPoint(x: middle.x + radiusX * cos(angle) + jitterX, y: middle.y + radiusY * sin(angle) + jitterY)
            let box = nameBox(centre: point, face: CrewConstellation.memberSize)
            let reach = CrewConstellation.leadSize / 2 + leadGap
            let across = max(box.minX - middle.x, 0, middle.x - box.maxX)
            if box.maxY <= middle.y, across < reach {
                let least = (reach * reach - across * across).squareRoot()
                point.y -= max(0, least - (middle.y - box.maxY))
            }
            return point
        }
    }

    /// What the crew does now, as a phrase after the lead's name: "is talking with Maya and Quinn".
    static func now(_ items: [AgentRailItem]) -> String {
        let lead = items.first { $0.identity.role == .lead }
        let talkers = items.filter { $0.state == .discussing && $0.id != lead?.id }.map(\.identity.name)
        if !talkers.isEmpty { return "is talking with " + list(talkers) }
        if let lead {
            switch lead.state {
            case .working: return "is " + doing(lead.detail)
            case .thinking: return "is thinking"
            case .discussing: return "is in a huddle"
            case .waiting: return "is waiting for you"
            default: break
            }
        }
        if let other = items.first(where: { $0.state == .working && $0.id != lead?.id }) {
            return "and \(other.identity.name) are working"
        }
        return "is getting started"
    }

    private static func doing(_ detail: String?) -> String {
        switch detail {
        case "editing": return "editing files"
        case "reading": return "reading the code"
        case "tests": return "running tests"
        case "build": return "building"
        case "git": return "using git"
        case "search": return "searching"
        case "web": return "reading the web"
        case "delegating": return "handing out work"
        default: return "working"
        }
    }

    private static func list(_ names: [String]) -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }
}

/// The crew as a constellation: the lead large at the middle, the others on a ring with dotted
/// links to the lead, and an amber link between faces in one huddle. A ring is the idle and
/// running layout. `compact` is one row of faces, for the stages that read text.
///
/// Only the lead moves, and only while a run works (`hero`). The others are still faces: a ring of
/// moving faces beside a plan is noise.
struct CrewConstellation: View {
    let items: [AgentRailItem]
    /// A run works, so the lead's figure moves.
    var running = false
    /// Every run is stopped: the faces sleep and the links are off.
    var asleep = false
    var compact = false
    /// The advisers of the plan that waits (the ids or the names its route holds): their faces get a dashed ring.
    var advisers: [String] = []

    static let height: CGFloat = 340
    static let leadSize: CGFloat = 96
    static let memberSize: CGFloat = 56
    private static let compactSize: CGFloat = 32

    @Environment(\.isSnapshot) private var isSnapshot

    private var reduced: Bool { isSnapshot || CrewInk.motionIsReduced() }

    private var shown: CrewConstellationLayout.Shown {
        CrewConstellationLayout.shown(asleep ? items.map { var item = $0; item.state = .asleep; return item } : items)
    }

    var body: some View {
        Group {
            if items.isEmpty {
                Text("No agents yet. Run a Crew task and they appear here.")
                    .font(Typography.subheadline)
                    .foregroundStyle(CrewInk.tertiary)
                    .frame(maxWidth: .infinity, minHeight: compact ? 40 : Self.height)
            } else if compact {
                row
            } else {
                ring
            }
        }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Crew, \(items.count) agents")
    }

    // MARK: The ring

    private var ring: some View {
        let shown = self.shown
        return GeometryReader { proxy in
            let size = proxy.size
            let middle = CrewConstellationLayout.centre(in: size)
            let points = CrewConstellationLayout.points(for: shown.members.map(\.id), in: size)
            ZStack {
                Canvas { context, canvas in
                    Self.drawLinks(context, shown: shown, middle: middle, points: points, asleep: asleep, canvas: canvas)
                }
                if let lead = shown.lead {
                    labelled(lead, size: Self.leadSize, hero: running).position(middle)
                }
                ForEach(Array(shown.members.enumerated()), id: \.element.id) { index, item in
                    labelled(item, size: Self.memberSize, hero: false).position(points[index])
                }
                if shown.overflow > 0 {
                    OnInkChip("+\(shown.overflow) more")
                        .position(x: size.width - 44, y: size.height - 22)
                }
            }
        }
        .frame(height: Self.height)
    }

    /// A face with its name and state under it. The label is an overlay, so the face alone sits on
    /// its point.
    private func labelled(_ item: AgentRailItem, size: CGFloat, hero: Bool) -> some View {
        face(item, size: size, hero: hero)
            .overlay(alignment: .top) { caption(item).offset(y: size + 8) }
    }

    private static let busy: Set<AgentFaceState> = [.working, .thinking, .discussing, .listening]

    private static func drawLinks(
        _ context: GraphicsContext, shown: CrewConstellationLayout.Shown, middle: CGPoint,
        points: [CGPoint], asleep: Bool, canvas: CGSize
    ) {
        // The orbit the others sit on: a faint dotted ellipse, so the faces read as one system. An
        // inner and an outer ring and a scale of ticks are the instrument around it. All static.
        let (radiusX, radiusY) = CrewConstellationLayout.radii(in: canvas)
        func ellipse(_ scale: Double, _ alpha: Double, dash: [CGFloat] = [0.5, 7]) {
            let (rx, ry) = (min(radiusX * scale, canvas.width / 2 - 8), min(radiusY * scale, middle.y - 4))
            context.stroke(
                Path(ellipseIn: CGRect(x: middle.x - rx, y: middle.y - ry, width: rx * 2, height: ry * 2)),
                with: .color(CrewInk.tertiary.opacity(alpha)), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: dash))
        }
        ellipse(1, 0.2)
        ellipse(0.55, 0.1)
        ellipse(1.25, 0.1)
        let (outerX, outerY) = (min(radiusX * 1.25, canvas.width / 2 - 8), min(radiusY * 1.25, middle.y - 4))
        var ticks = Path()
        for step in 0..<12 {
            let angle = Double(step) * .pi / 6
            ticks.move(to: CGPoint(x: middle.x + outerX * cos(angle), y: middle.y + outerY * sin(angle)))
            ticks.addLine(to: CGPoint(x: middle.x + (outerX + 6) * cos(angle), y: middle.y + (outerY + 6) * sin(angle)))
        }
        context.stroke(ticks, with: .color(CrewInk.tertiary.opacity(0.25)), style: StrokeStyle(lineWidth: 1, lineCap: .round))
        guard let lead = shown.lead, !asleep else { return }
        for (index, member) in shown.members.enumerated() {
            let color = busy.contains(member.state) ? CrewInk.machine.opacity(0.55) : CrewInk.tertiary.opacity(0.4)
            link(context, from: middle, leadSize / 2 + 4, to: points[index], memberSize / 2 + 4, color: color)
        }
        let nodes = [middle] + points
        let boxes = nodes.enumerated().map {
            CrewConstellationLayout.keepOut(centre: $0.element, face: $0.offset == 0 ? leadSize : memberSize)
        }
        for (a, b) in AgentRail.discussionLinks([lead] + shown.members) {
            let others = boxes.enumerated().filter { $0.offset != a && $0.offset != b }.map(\.element)
            let names = [a, b].map { CrewConstellationLayout.nameBox(centre: nodes[$0], face: $0 == 0 ? leadSize : memberSize) }
            let control = CrewConstellationLayout.bowControl(
                from: nodes[a], to: nodes[b], middle: middle, radii: (radiusX, radiusY), clearance: leadSize / 2 + 24,
                avoiding: others, leavingNames: names)
            bow(context, from: nodes[a], (a == 0 ? leadSize : memberSize) / 2 + 4,
                to: nodes[b], (b == 0 ? leadSize : memberSize) / 2 + 4, control: control, color: CrewInk.warning.opacity(0.8))
        }
    }

    /// A huddle's link curves out, away from the lead, so it passes beside the names under the faces
    /// and not through them.
    private static func bow(
        _ context: GraphicsContext, from a: CGPoint, _ gapA: CGFloat, to b: CGPoint, _ gapB: CGFloat,
        control: CGPoint, color: Color
    ) {
        func unit(_ dx: CGFloat, _ dy: CGFloat) -> (CGFloat, CGFloat) {
            let length = hypot(dx, dy)
            return length < 1 ? (0, -1) : (dx / length, dy / length)
        }
        let (ax, ay) = unit(control.x - a.x, control.y - a.y)
        let (bx, by) = unit(control.x - b.x, control.y - b.y)
        var path = Path()
        path.move(to: CGPoint(x: a.x + ax * gapA, y: a.y + ay * gapA))
        path.addQuadCurve(to: CGPoint(x: b.x + bx * gapB, y: b.y + by * gapB), control: control)
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [0.5, 5]))
    }

    /// A dotted line between two faces, kept off both of them.
    private static func link(
        _ context: GraphicsContext, from a: CGPoint, _ gapA: CGFloat, to b: CGPoint, _ gapB: CGFloat, color: Color
    ) {
        let length = hypot(b.x - a.x, b.y - a.y)
        guard length > gapA + gapB + 4 else { return }
        let (ux, uy) = ((b.x - a.x) / length, (b.y - a.y) / length)
        var path = Path()
        path.move(to: CGPoint(x: a.x + ux * gapA, y: a.y + uy * gapA))
        path.addLine(to: CGPoint(x: b.x - ux * gapB, y: b.y - uy * gapB))
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [0.5, 5]))
    }

    // MARK: A row

    private var row: some View {
        let shown = self.shown
        let all = (shown.lead.map { [$0] } ?? []) + shown.members
        return HStack(alignment: .top, spacing: 28) {
            ForEach(all) { item in
                let adviser = CrewConstellationLayout.isAdviser(item, in: advisers)
                VStack(spacing: 6) {
                    face(item, size: Self.compactSize, hero: false)
                        .background {
                            if adviser {
                                AgentFaceShape(silhouette: item.identity.role.silhouette)
                                    .stroke(CrewInk.machine, style: StrokeStyle(lineWidth: 1.2, dash: [3, 3]))
                                    .frame(width: Self.compactSize + 10, height: Self.compactSize + 10)
                            }
                        }
                        .accessibilityHint(adviser ? "Advises on this plan." : "")
                    caption(item, stateWord: item.state != .idle)
                }
            }
            if shown.overflow > 0 { OnInkChip("+\(shown.overflow) more").padding(.top, 6) }
            Spacer(minLength: 0)
        }
    }

    // MARK: Parts

    private func face(_ item: AgentRailItem, size: CGFloat, hero: Bool) -> some View {
        AgentFaceView(
            identity: item.identity, state: item.state, size: size, hero: hero,
            reducedMotion: reduced || !hero, since: item.since, contextClearedAt: item.contextClearedAt)
    }

    /// The name, and under it the state word. A face that does nothing has its name alone.
    private func caption(_ item: AgentRailItem, stateWord: Bool = true) -> some View {
        VStack(spacing: 1) {
            Text(item.identity.shortName).foregroundStyle(CrewInk.secondary)
            if stateWord {
                Text(Self.stateWord(item)).textCase(.uppercase).tracking(0.8).foregroundStyle(Self.tint(item.state))
            }
        }
        .font(Typography.monoSmall)
        .lineLimit(1)
        .fixedSize()
        .accessibilityHidden(true)
    }

    /// The word under a face. A face that works says what it does ("editing", "tests"), when the kit's
    /// kind is one that it knows, and else "working".
    static func stateWord(_ item: AgentRailItem) -> String {
        guard item.state == .working, let detail = item.detail,
              ["editing", "reading", "tests", "build", "git", "search", "web", "delegating"].contains(detail)
        else { return word(item.state) }
        return detail
    }

    private static func word(_ state: AgentFaceState) -> String {
        switch state {
        case .idle: return "idle"
        case .listening: return "listening"
        case .thinking: return "thinking"
        case .discussing: return "talking"
        case .working: return "working"
        case .waiting: return "waiting"
        case .done: return "done"
        case .error: return "error"
        case .overBudget: return "budget"
        case .asleep: return "asleep"
        }
    }

    private static func tint(_ state: AgentFaceState) -> Color {
        switch state {
        case .working, .thinking, .discussing, .listening: return CrewInk.machine
        case .waiting: return CrewInk.warning
        case .error: return CrewInk.danger
        default: return CrewInk.tertiary
        }
    }
}
