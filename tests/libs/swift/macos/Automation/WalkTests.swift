internal import CustomDump
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Node: Equatable, Identifiable, Sendable {
    let id: Int
    let parent: Int?
}

private struct Interface: Sendable {
    let children: [Int: [Int]]
    var surfaces: Set<Int> = []
    var silent: Set<Int> = []

    func walked(
        from starts: [(id: Int, reach: ApplicationSession.Reach, depth: Int)] = [(0, .window, .max)], budget: Int = 100, patience: Int = 100, prefersNewSurfaces: Bool = false,
        isStopped: (Int) -> Bool = { _ in false }
    ) -> (elements: [Int], headers: [Int], truncated: [Int], prioritized: [Int], waves: [[Int]]) {
        var walk = ApplicationSession.Walk<Node>(from: starts, budget: budget, patience: patience, prefersNewSurfaces: prefersNewSurfaces)
        var waves: [[Int]] = []
        while case let visits = walk.next(isStopped: isStopped(waves.count)), !visits.isEmpty {
            waves.append(visits.map(\.id))
            walk.record(visits.map { visit in (visit, reading(at: visit)) }, unanswered: visits.count { visit in silent.contains(visit.id) }, asked: .now, parent: \.parent)
        }
        return (walk.elements.keys.sorted(), walk.headers.sorted(), walk.truncated.sorted(), walk.prioritized.sorted(), waves)
    }

    private func reading(at visit: ApplicationSession.Walk<Node>.Visit) -> ApplicationSession.Walk<Node>.Reading {
        let below = visit.reach == .application || visit.depth <= 0 ? [] : children[visit.id] ?? []
        return silent.contains(visit.id)
            ? .init(truncated: [visit.parent ?? visit.id])
            : .init(
                node: Node(id: visit.id, parent: visit.parent), depth: visit.reach == .application ? nil : visit.depth,
                next: below.map { child in .init(id: child, parent: visit.id, reach: visit.reach, depth: visit.depth - 1) }, isNewSurface: surfaces.contains(visit.id))
    }
}

private let window = Interface(children: [0: [1, 2], 1: [3, 4], 2: [5], 5: [6]])

// --- [TESTS] ---------------------------------------------------------------------------

struct WalkTests {
    @Test func readsEachElementOnceLevelByLevel() {
        let walked = window.walked()
        expectNoDifference(walked.waves, [[0], [1, 2], [3, 4, 5], [6]])
        expectNoDifference(walked.elements, [0, 1, 2, 3, 4, 5, 6])
        expectNoDifference(walked.truncated, [])
    }

    @Test(arguments: [(3, [0, 1, 2], [1, 1, 2]), (5, [0, 1, 2, 3, 4], [2]), (7, [0, 1, 2, 3, 4, 5, 6], [])]) func namesTheParentsOfWhatItsBudgetLeavesOut(
        budget: Int, elements: [Int], truncated: [Int]
    ) {
        let walked = window.walked(budget: budget)
        expectNoDifference(walked.elements, elements)
        expectNoDifference(walked.truncated, truncated)
    }

    @Test func endsWhereStoppedAndNamesTheParentsOfTheRest() {
        let walked = window.walked(isStopped: { waves in waves == 2 })
        expectNoDifference(walked.elements, [0, 1, 2])
        expectNoDifference(walked.truncated, [1, 1, 2])
    }

    @Test(arguments: [(2, [[0], [1, 2, 3]], [0, 0, 3]), (3, [[0], [1, 2, 3], [7]], [0, 0])]) func stopsAskingOnceTooManyGaveNoAnswer(patience: Int, waves: [[Int]], truncated: [Int]) {
        let walked = Interface(children: [0: [1, 2, 3], 3: [7]], silent: [1, 2]).walked(patience: patience)
        expectNoDifference(walked.waves, waves)
        expectNoDifference(walked.truncated, truncated)
    }

    @Test func readsAnElementAgainWhereADeeperVisitReachesIt() {
        let menu = Interface(children: [0: [1], 1: [2], 2: [3], 9: [1], 8: [9]])
        expectNoDifference(menu.walked(from: [(0, .menu, 1), (9, .menu, 3)]).waves, [[0, 9], [1], [2], [3]])
        expectNoDifference(menu.walked(from: [(0, .menu, 1), (8, .menu, 4)]).waves, [[0, 8], [1, 9], [1], [2], [3]])
        expectNoDifference(menu.walked(from: [(0, .menu, 1)]).elements, [0, 1])
    }

    @Test func keepsAnElementReadForItsHeaderAloneApartUntilItIsReadInFull() {
        expectNoDifference(window.walked(from: [(5, .application, 0), (2, .window, .max)]).headers, [])
        expectNoDifference(window.walked(from: [(1, .application, 0), (2, .window, .max)]).headers, [1])
    }

    @Test func startsAgainAtANewSurfaceAndKeepsWhatLeadsToIt() {
        let sheet = Interface(children: window.children, surfaces: [5, 6])
        let walked = sheet.walked(prefersNewSurfaces: true)
        expectNoDifference(walked.elements, [0, 2, 5, 6])
        expectNoDifference(walked.prioritized, [5])
        expectNoDifference(sheet.walked().prioritized, [])
    }
}
