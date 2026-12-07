import XCTest

@testable import WhisperMaster

/// Where the faces of the Crew go, what the Stage says the crew does, how the task list groups,
/// and the small formatters of the console. All pure.
final class CrewConstellationLayoutTests: XCTestCase {
    private func item(
        _ name: String, _ role: AgentFaceRole = .component, _ state: AgentFaceState = .idle,
        detail: String? = nil, group: String? = nil
    ) -> AgentRailItem {
        AgentRailItem(
            id: "p/" + name.lowercased(), identity: AgentFaceIdentity(name: name, role: role), state: state,
            detail: detail, discussionGroup: group)
    }

    private func crew(_ members: Int, lead: AgentFaceState = .idle) -> [AgentRailItem] {
        [item("Atlas", .lead, lead)] + (0..<members).map { item("M\($0)") }
    }

    private let size = CGSize(width: 840, height: CrewConstellation.height)

    // MARK: Cap and overflow

    func testTheLeadAndSevenOthersShowAndTheRestAreCounted() {
        let shown = CrewConstellationLayout.shown(crew(11))
        XCTAssertEqual(shown.lead?.identity.name, "Atlas")
        XCTAssertEqual(shown.members.count, 7)
        XCTAssertEqual(shown.overflow, 4)
        XCTAssertEqual(shown.members.count + 1, CrewConstellationLayout.nodeLimit)
    }

    func testEightFacesShowAllAndNineShowOneMore() {
        XCTAssertEqual(CrewConstellationLayout.shown(crew(7)).overflow, 0)
        XCTAssertEqual(CrewConstellationLayout.shown(crew(7)).members.count, 7)
        XCTAssertEqual(CrewConstellationLayout.shown(crew(8)).overflow, 1)
    }

    func testAnEmptyCrewShowsNothing() {
        let shown = CrewConstellationLayout.shown([])
        XCTAssertNil(shown.lead)
        XCTAssertTrue(shown.members.isEmpty)
        XCTAssertEqual(shown.overflow, 0)
    }

    func testTheFirstFaceLeadsWhenNoneHasTheLeadRole() {
        let shown = CrewConstellationLayout.shown([item("Maya", .pm), item("Quinn", .qa)])
        XCTAssertNotNil(shown.lead)
        XCTAssertEqual(shown.members.count, 1)
    }

    /// A face that needs a person stays when the others are cut.
    func testAFaceThatWaitsForAPersonIsNotCut() {
        var items = crew(11)
        items[11] = item("Z", .component, .waiting)
        let shown = CrewConstellationLayout.shown(items)
        XCTAssertTrue(shown.members.contains { $0.identity.name == "Z" })
    }

    // MARK: Slots

    func testSlotsFollowTheIdsAndNoStateMovesAFace() {
        let idle = crew(5)
        var busy = idle
        busy[2].state = .working
        busy[4].state = .discussing
        busy[1].state = .waiting
        let a = CrewConstellationLayout.shown(idle).members.map(\.id)
        let b = CrewConstellationLayout.shown(busy).members.map(\.id)
        XCTAssertEqual(a, a.sorted())
        XCTAssertEqual(a, b)
        XCTAssertEqual(
            CrewConstellationLayout.points(for: a, in: size), CrewConstellationLayout.points(for: b, in: size))
    }

    func testPositionsAreStableAcrossCalls() {
        let ids = (0..<7).map { "p/m\($0)" }
        let first = CrewConstellationLayout.points(for: ids, in: size)
        for _ in 0..<5 { XCTAssertEqual(CrewConstellationLayout.points(for: ids, in: size), first) }
        XCTAssertEqual(first.count, 7)
    }

    func testJitterIsAtMostSixPointsOnEachAxis() {
        for count in 1...7 {
            let ids = (0..<count).map { "p/member-\($0)" }
            let points = CrewConstellationLayout.points(for: ids, in: size)
            let middle = CrewConstellationLayout.centre(in: size)
            let (rx, ry) = CrewConstellationLayout.radii(in: size)
            let step = 360.0 / Double(count)
            let start = count == 1 ? 0 : (count.isMultiple(of: 2) ? -90 + step / 2 : -90)
            for (index, point) in points.enumerated() {
                let angle = (start + step * Double(index)) * .pi / 180
                XCTAssertLessThanOrEqual(abs(point.x - (middle.x + rx * cos(angle))), 6.0001, "x, \(count) faces")
                XCTAssertLessThanOrEqual(abs(point.y - (middle.y + ry * sin(angle))), 6.0001, "y, \(count) faces")
            }
        }
    }

    func testNoFaceSitsUnderTheLeadOrItsName() {
        for width in [480.0, 600, 840] {
            let box = CGSize(width: width, height: CrewConstellation.height)
            let middle = CrewConstellationLayout.centre(in: box)
            // The lead is 96 pt, and its name and state word are two lines under it, at most 72 pt wide ("LISTENING").
            let (lead, member) = (CrewConstellation.leadSize, CrewConstellation.memberSize)
            let leadFace = CGRect(x: middle.x - lead / 2, y: middle.y - lead / 2, width: lead, height: lead)
            let name = CGRect(x: middle.x - 36, y: middle.y + lead / 2, width: 72, height: 36)
            for count in 1...7 {
                let ids = (0..<count).map { "p/m\($0)" }
                for point in CrewConstellationLayout.points(for: ids, in: box) {
                    let face = CGRect(x: point.x - member / 2, y: point.y - member / 2, width: member, height: member)
                    XCTAssertFalse(face.intersects(leadFace), "lead, \(count) faces at \(width) pt")
                    XCTAssertFalse(face.intersects(name), "lead name, \(count) faces at \(width) pt")
                }
            }
        }
    }

    /// The ring has a thin margin at the top: the name of the face there sits 2 pt from the lead's face before the
    /// jitter. A face that the jitter lowered is lifted, so no name touches the lead, at any width and for any ids.
    func testTheNameOfEveryFaceClearsTheLeadFace() {
        for width in [480.0, 600, 840] {
            let box = CGSize(width: width, height: CrewConstellation.height)
            let middle = CrewConstellationLayout.centre(in: box)
            for seed in 0..<40 {
                for count in 1...7 {
                    let ids = (0..<count).map { "p/s\(seed)-m\($0)" }
                    for point in CrewConstellationLayout.points(for: ids, in: box) {
                        let name = CrewConstellationLayout.nameBox(centre: point, face: CrewConstellation.memberSize)
                        let reach = hypot(
                            max(name.minX - middle.x, 0, middle.x - name.maxX),
                            max(name.minY - middle.y, 0, middle.y - name.maxY))
                        XCTAssertGreaterThanOrEqual(
                            reach, CrewConstellation.leadSize / 2 + 2, "\(count) faces, seed \(seed), \(width) pt")
                    }
                }
            }
        }
    }

    /// The lift never lowers a face and never moves one by more than the jitter.
    func testTheLiftStaysWithinTheJitterOnEachAxis() {
        let box = CGSize(width: 840, height: CrewConstellation.height)
        let middle = CrewConstellationLayout.centre(in: box)
        let (rx, ry) = CrewConstellationLayout.radii(in: box)
        for seed in 0..<40 {
            for count in 1...7 {
                let ids = (0..<count).map { "p/s\(seed)-m\($0)" }
                let step = 360.0 / Double(count)
                let start = count == 1 ? 0 : (count.isMultiple(of: 2) ? -90 + step / 2 : -90)
                for (index, point) in CrewConstellationLayout.points(for: ids, in: box).enumerated() {
                    let angle = (start + step * Double(index)) * .pi / 180
                    XCTAssertLessThanOrEqual(abs(point.y - (middle.y + ry * sin(angle))), 6.0001)
                    XCTAssertLessThanOrEqual(abs(point.x - (middle.x + rx * cos(angle))), 6.0001)
                }
            }
        }
    }

    func testAWorkingFaceNamesItsDetailWord() {
        func word(_ state: AgentFaceState, _ detail: String?) -> String {
            CrewConstellation.stateWord(item("Atlas", .lead, state, detail: detail))
        }
        for detail in ["editing", "reading", "tests", "build", "git", "search", "web", "delegating"] {
            XCTAssertEqual(word(.working, detail), detail)
        }
        XCTAssertEqual(word(.working, nil), "working")
        XCTAssertEqual(word(.working, ""), "working")
        XCTAssertEqual(word(.working, "rm -rf"), "working", "a word that the kit does not name is never shown")
        XCTAssertEqual(word(.thinking, "editing"), "thinking", "only a working face names its work")
        XCTAssertEqual(word(.idle, nil), "idle")
        XCTAssertEqual(word(.discussing, nil), "talking")
    }

    func testFacesStayInsideTheStageAndApart() {
        for count in 1...7 {
            let ids = (0..<count).map { "p/m\($0)" }
            let points = CrewConstellationLayout.points(for: ids, in: size)
            for point in points {
                XCTAssertGreaterThan(point.x, 20)
                XCTAssertLessThan(point.x, size.width - 20)
                XCTAssertGreaterThan(point.y, 20)
                XCTAssertLessThan(point.y, size.height - 20)
            }
            for (i, a) in points.enumerated() {
                for b in points.dropFirst(i + 1) { XCTAssertGreaterThan(hypot(a.x - b.x, a.y - b.y), 60) }
            }
        }
    }

    /// A huddle link between two faces across the ring bows past the lead, and one between neighbours
    /// bows by no more than 84 pt.
    func testAHuddleLinkAcrossTheRingClearsTheLead() {
        let ids = (0..<4).map { "p/m\($0)" }
        let points = CrewConstellationLayout.points(for: ids, in: size)
        let middle = CrewConstellationLayout.centre(in: size)
        let radii = CrewConstellationLayout.radii(in: size)
        // The curve's peak, at the middle of its parameter.
        func peak(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            let c = CrewConstellationLayout.bowControl(from: a, to: b, middle: middle, radii: radii, clearance: 68)
            return CGPoint(x: (a.x + b.x) / 4 + c.x / 2, y: (a.y + b.y) / 4 + c.y / 2)
        }
        let across = peak(points[0], points[2])
        XCTAssertGreaterThan(hypot(across.x - middle.x, across.y - middle.y), 44 + 8, "past the lead's face")
        XCTAssertLessThan(across.y, middle.y, "over the lead, not through its name")
        let near = CrewConstellationLayout.bowControl(from: points[0], to: points[1], middle: middle, radii: radii, clearance: 68)
        let halfway = CGPoint(x: (points[0].x + points[1].x) / 2, y: (points[0].y + points[1].y) / 2)
        XCTAssertLessThanOrEqual(hypot(near.x - halfway.x, near.y - halfway.y), 84.0001)
    }

    /// Each huddle curve keeps clear of the face and the name of every face it does not join, and not
    /// only of the lead. The ring of the Stage render (the lead and four others, one huddle across it)
    /// is the case that ran through a face when the bow always went up.
    func testEveryHuddleCurveClearsEveryOtherFaceAndName() {
        let names = ["iris", "maya", "pixel", "quinn"]
        for width in [584.0, 710, 840] {
            let box = CGSize(width: width, height: CrewConstellation.height)
            let middle = CrewConstellationLayout.centre(in: box)
            let radii = CrewConstellationLayout.radii(in: box)
            for count in 2...4 {
                let ids = names.prefix(count).map { "/Users/you/code/typing-sucks/" + $0 }
                let nodes = [middle] + CrewConstellationLayout.points(for: ids, in: box)
                let boxes = nodes.enumerated().map {
                    CrewConstellationLayout.keepOut(
                        centre: $0.element, face: $0.offset == 0 ? CrewConstellation.leadSize : CrewConstellation.memberSize)
                }
                for a in nodes.indices {
                    for b in nodes.indices where b > a {
                        let others = boxes.enumerated().filter { $0.offset != a && $0.offset != b }.map(\.element)
                        let names = [a, b].map {
                            CrewConstellationLayout.nameBox(
                                centre: nodes[$0], face: $0 == 0 ? CrewConstellation.leadSize : CrewConstellation.memberSize)
                        }
                        let control = CrewConstellationLayout.bowControl(
                            from: nodes[a], to: nodes[b], middle: middle, radii: radii,
                            clearance: CrewConstellation.leadSize / 2 + 24, avoiding: others, leavingNames: names)
                        let gap = CrewConstellationLayout.nearest(nodes[a], control, nodes[b], to: others)
                        XCTAssertGreaterThan(gap, 6, "link \(a)-\(b), \(count) faces at \(width) pt")
                        // A link across the ring leaves its own faces without running through their names.
                        let halfway = CGPoint(x: (nodes[a].x + nodes[b].x) / 2, y: (nodes[a].y + nodes[b].y) / 2)
                        if hypot(halfway.x - middle.x, halfway.y - middle.y) < CrewConstellation.leadSize / 2 + 24 {
                            let own = CrewConstellationLayout.nearest(nodes[a], control, nodes[b], to: names)
                            XCTAssertGreaterThan(own, 0, "own names, link \(a)-\(b), \(count) faces at \(width) pt")
                        }
                    }
                }
            }
        }
    }

    func testAnAdviserIsFoundByAgentIdOrByName() {
        let maya = item("Maya", .pm)
        XCTAssertTrue(CrewConstellationLayout.isAdviser(maya, in: ["Maya"]))
        XCTAssertTrue(CrewConstellationLayout.isAdviser(maya, in: ["Quinn", "maya"]))
        let byId = AgentRailItem(id: "/p/pm", identity: AgentFaceIdentity(name: "Maya", role: .pm), state: .idle)
        XCTAssertTrue(CrewConstellationLayout.isAdviser(byId, in: ["pm"]))
        XCTAssertFalse(CrewConstellationLayout.isAdviser(maya, in: ["Quinn", "qa"]))
        XCTAssertFalse(CrewConstellationLayout.isAdviser(maya, in: []))
    }

    func testTheTallyLabelAgreesWithItsCount() {
        func labels(_ tally: CrewRunTally) -> [String] { CrewStageView.tallyCells(tally).map(\.label) }
        XCTAssertEqual(labels(CrewRunTally(edits: 1, tests: 1, huddles: 1, blocked: 1)), ["Edit", "Test", "Huddle", "Blocked"])
        XCTAssertEqual(labels(CrewRunTally(edits: 2, tests: 0, huddles: 12, blocked: 0)), ["Edits", "Tests", "Huddles", "Blocked"])
        XCTAssertEqual(CrewStageView.tallyCells(CrewRunTally(edits: 2, tests: 1, huddles: 1, blocked: 0)).map(\.count), [2, 1, 1, 0])
        // Each counter carries the shape of its mark, and only the stop is an alert.
        let cells = CrewStageView.tallyCells(CrewRunTally())
        XCTAssertEqual(cells.map(\.kind), [.edit, .test, .huddle, .blocked])
        XCTAssertEqual(cells.map(\.alert), [false, false, false, true])
    }

    func testAPercentThatIsNoNumberStillFitsAnInt() {
        XCTAssertEqual(CrewInk.percent(38.4), 38)
        XCTAssertEqual(CrewInk.percent(-88), -88)
        XCTAssertEqual(CrewInk.percent(1e300), 1000)
        XCTAssertEqual(CrewInk.percent(.infinity), 0)
        XCTAssertEqual(CrewInk.percent(.nan), 0)
    }

    func testNoIdsGiveNoPoints() {
        XCTAssertTrue(CrewConstellationLayout.points(for: [], in: size).isEmpty)
    }

    // MARK: What the crew does

    func testNowNamesWhoIsTalking() {
        let two = [item("Atlas", .lead, .discussing), item("Maya", .pm, .discussing, group: "g"),
                   item("Quinn", .qa, .discussing, group: "g")]
        XCTAssertEqual(CrewConstellationLayout.now(two), "is talking with Maya and Quinn")
        let one = [item("Atlas", .lead, .working), item("Maya", .pm, .discussing, group: "g")]
        XCTAssertEqual(CrewConstellationLayout.now(one), "is talking with Maya")
        let three = [item("Atlas", .lead), item("A", .pm, .discussing), item("B", .qa, .discussing),
                     item("C", .design, .discussing)]
        XCTAssertEqual(CrewConstellationLayout.now(three), "is talking with A, B and C")
    }

    func testNowNamesWhatTheLeadDoes() {
        func lead(_ state: AgentFaceState, _ detail: String? = nil) -> [AgentRailItem] {
            [item("Atlas", .lead, state, detail: detail), item("Maya", .pm)]
        }
        XCTAssertEqual(CrewConstellationLayout.now(lead(.working, "editing")), "is editing files")
        XCTAssertEqual(CrewConstellationLayout.now(lead(.working, "tests")), "is running tests")
        XCTAssertEqual(CrewConstellationLayout.now(lead(.working, "build")), "is building")
        XCTAssertEqual(CrewConstellationLayout.now(lead(.working, "reading")), "is reading the code")
        XCTAssertEqual(CrewConstellationLayout.now(lead(.working, "mystery tool")), "is working")
        XCTAssertEqual(CrewConstellationLayout.now(lead(.working)), "is working")
        XCTAssertEqual(CrewConstellationLayout.now(lead(.thinking)), "is thinking")
        XCTAssertEqual(CrewConstellationLayout.now(lead(.discussing)), "is in a huddle")
        XCTAssertEqual(CrewConstellationLayout.now(lead(.waiting)), "is waiting for you")
    }

    func testNowFallsBackToAnotherWorkerThenToStarting() {
        let other = [item("Atlas", .lead), item("Tapper", .component, .working)]
        XCTAssertEqual(CrewConstellationLayout.now(other), "and Tapper are working")
        XCTAssertEqual(CrewConstellationLayout.now([item("Atlas", .lead), item("Maya", .pm)]), "is getting started")
        XCTAssertEqual(CrewConstellationLayout.now([]), "is getting started")
    }

    // MARK: The task list

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private var noon: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 12))!
    }

    private func task(_ id: String, ago: TimeInterval, needs: Bool = false) -> CrewTask {
        var task = CrewTask(id: id, project: "/p", title: id, state: needs ? .waiting : .changed,
                            at: noon.addingTimeInterval(-ago), costUSD: 1, runCount: 1)
        task.needsYou = needs
        return task
    }

    func testTasksGroupAsNeedsYouThenTodayThenEarlier() {
        let tasks = [task("old", ago: 3 * 86400), task("today", ago: 3600), task("asks", ago: 6 * 86400, needs: true),
                     task("asks-today", ago: 60, needs: true), task("old-2", ago: 2 * 86400)]
        let groups = CrewTaskGroups.group(tasks, now: noon, calendar: calendar)
        XCTAssertEqual(groups.map(\.title), ["Needs you", "Today", "Earlier"])
        XCTAssertEqual(groups[0].tasks.map(\.id), ["asks", "asks-today"])
        XCTAssertEqual(groups[1].tasks.map(\.id), ["today"])
        XCTAssertEqual(groups[2].tasks.map(\.id), ["old", "old-2"])
    }

    func testAnEmptyGroupIsLeftOut() {
        let groups = CrewTaskGroups.group([task("today", ago: 60)], now: noon, calendar: calendar)
        XCTAssertEqual(groups.map(\.title), ["Today"])
        XCTAssertTrue(CrewTaskGroups.group([], now: noon, calendar: calendar).isEmpty)
    }

    func testEveryStateHasAShapeAndWords() {
        let states: [CrewTask.State] = [.waiting, .changed, .noChange, .blocked, .stopped, .error]
        XCTAssertEqual(Set(states.map { $0.words }).count, states.count)
        XCTAssertEqual(CrewStateGlyph.kind(for: .waiting), .waiting)
        XCTAssertEqual(CrewStateGlyph.kind(for: .changed), .changed)
        XCTAssertEqual(CrewStateGlyph.kind(for: .noChange), .noChange)
        XCTAssertEqual(CrewStateGlyph.kind(for: .blocked), .error)
        XCTAssertEqual(CrewStateGlyph.kind(for: .error), .error)
        XCTAssertEqual(CrewStateGlyph.kind(for: .stopped), .stopped)
    }

    // MARK: Formatters

    func testAge() {
        XCTAssertEqual(CrewInk.age(0), "now")
        XCTAssertEqual(CrewInk.age(59), "now")
        XCTAssertEqual(CrewInk.age(-30), "now")
        XCTAssertEqual(CrewInk.age(60), "1 min")
        XCTAssertEqual(CrewInk.age(240), "4 min")
        XCTAssertEqual(CrewInk.age(3600 * 2 + 5), "2 h")
        XCTAssertEqual(CrewInk.age(86400 * 6 + 100), "6 d")
        XCTAssertEqual(CrewInk.age(86400 * 5.9, precise: true), "5.9 d")
        XCTAssertEqual(CrewInk.age(86400 * 12, precise: true), "12 d")
        XCTAssertEqual(CrewInk.age(7200, precise: true), "2 h")
    }

    func testClock() {
        XCTAssertEqual(CrewInk.clock(ms: 257_000), "4:17")
        XCTAssertEqual(CrewInk.clock(ms: 0), "0:00")
        XCTAssertEqual(CrewInk.clock(ms: -5), "0:00")
        XCTAssertEqual(CrewInk.clock(ms: 3_725_000), "62:05")
    }

    func testPullNumber() {
        XCTAssertEqual(CrewInk.pullNumber("https://github.com/corkkam/whisper-master/pull/101"), "101")
        XCTAssertEqual(CrewInk.pullNumber("https://github.com/o/r/pull/7/files"), "7")
        XCTAssertNil(CrewInk.pullNumber("https://github.com/o/r/pull/"))
        XCTAssertNil(CrewInk.pullNumber("https://github.com/o/r/issues/4"))
        XCTAssertNil(CrewInk.pullNumber(""))
    }

    func testMoney() {
        XCTAssertEqual(CrewInk.money(1.239), "$1.24")
        XCTAssertEqual(CrewInk.money(0), "$0.00")
    }
}