internal import CustomDump
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private let window = Hierarchy(children: [0: [1, 2], 1: [3, 4], 2: [5], 5: [6]])

private struct Node: Equatable, Identifiable, Sendable {
    let id: Int
    let parent: Int?
}

private struct Hierarchy: Sendable {
    let children: [Int: [Int]]
    var surfaces: Set<Int> = []
    var silent: Set<Int> = []

    func traversed(
        from starts: [(id: Int, scope: ApplicationSession.TraversalScope, depth: Int)] = [(0, .window, .max)], budget: Int = 100, maxUnanswered: Int = 100, prefersNewSurfaces: Bool = false,
        isStopped: (Int) -> Bool = { _ in false }
    ) -> (elements: [Int], unexpanded: [Int], truncated: [Int], newSurfaces: [Int], waves: [[Int]]) {
        var traversal = ApplicationSession.InterfaceTraversal<Node>(from: starts, budget: budget, maxUnanswered: maxUnanswered, prefersNewSurfaces: prefersNewSurfaces)
        var waves: [[Int]] = []
        while case let visits = traversal.next(isStopped: isStopped(waves.count)), !visits.isEmpty {
            waves.append(visits.map(\.id))
            traversal.record(visits.map { visit in (visit, reading(at: visit)) }, unanswered: visits.count { visit in silent.contains(visit.id) }, asked: .now, parent: \.parent)
        }
        return (traversal.elements.keys.sorted(), traversal.unexpanded.sorted(), traversal.truncated.sorted(), traversal.newSurfaces.sorted(), waves)
    }

    private func reading(at visit: ApplicationSession.InterfaceTraversal<Node>.Visit) -> ApplicationSession.InterfaceTraversal<Node>.Reading {
        let below = visit.scope == .application || visit.depth <= 0 ? [] : children[visit.id] ?? []
        return silent.contains(visit.id)
            ? .init(truncated: [visit.parent ?? visit.id])
            : .init(
                node: Node(id: visit.id, parent: visit.parent), depth: visit.scope == .application ? nil : visit.depth,
                next: below.map { child in .init(id: child, parent: visit.id, scope: visit.scope, depth: visit.depth - 1) }, isNewSurface: surfaces.contains(visit.id))
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct InterfaceTraversalTests {
    @Test func readsEachElementOnceLevelByLevel() {
        let traversed = window.traversed()
        expectNoDifference(traversed.waves, [[0], [1, 2], [3, 4, 5], [6]])
        expectNoDifference(traversed.elements, [0, 1, 2, 3, 4, 5, 6])
        expectNoDifference(traversed.truncated, [])
    }

    @Test(arguments: [(3, [0, 1, 2], [1, 1, 2]), (5, [0, 1, 2, 3, 4], [2]), (7, [0, 1, 2, 3, 4, 5, 6], [])]) func namesTheParentsOfWhatItsBudgetLeavesOut(
        budget: Int, elements: [Int], truncated: [Int]
    ) {
        let traversed = window.traversed(budget: budget)
        expectNoDifference(traversed.elements, elements)
        expectNoDifference(traversed.truncated, truncated)
    }

    @Test func endsWhereStoppedAndNamesTheParentsOfTheRest() {
        let traversed = window.traversed(isStopped: { waves in waves == 2 })
        expectNoDifference(traversed.elements, [0, 1, 2])
        expectNoDifference(traversed.truncated, [1, 1, 2])
    }

    @Test(arguments: [(2, [[0], [1, 2, 3]], [0, 0, 3]), (3, [[0], [1, 2, 3], [7]], [0, 0])]) func stopsAskingOnceTooManyGaveNoAnswer(maxUnanswered: Int, waves: [[Int]], truncated: [Int]) {
        let traversed = Hierarchy(children: [0: [1, 2, 3], 3: [7]], silent: [1, 2]).traversed(maxUnanswered: maxUnanswered)
        expectNoDifference(traversed.waves, waves)
        expectNoDifference(traversed.truncated, truncated)
    }

    @Test func readsAnElementAgainWhereADeeperVisitReachesIt() {
        let menu = Hierarchy(children: [0: [1], 1: [2], 2: [3], 9: [1], 8: [9]])
        expectNoDifference(menu.traversed(from: [(0, .menu, 1), (9, .menu, 3)]).waves, [[0, 9], [1], [2], [3]])
        expectNoDifference(menu.traversed(from: [(0, .menu, 1), (8, .menu, 4)]).waves, [[0, 8], [1, 9], [1], [2], [3]])
        expectNoDifference(menu.traversed(from: [(0, .menu, 1)]).elements, [0, 1])
    }

    @Test func keepsAnElementReadForItsHeaderAloneApartUntilItIsReadInFull() {
        expectNoDifference(window.traversed(from: [(5, .application, 0), (2, .window, .max)]).unexpanded, [])
        expectNoDifference(window.traversed(from: [(1, .application, 0), (2, .window, .max)]).unexpanded, [1])
    }

    @Test func startsAgainAtANewSurfaceAndKeepsWhatLeadsToIt() {
        let sheet = Hierarchy(children: window.children, surfaces: [5, 6])
        let traversed = sheet.traversed(prefersNewSurfaces: true)
        expectNoDifference(traversed.elements, [0, 2, 5, 6])
        expectNoDifference(traversed.newSurfaces, [5])
        expectNoDifference(sheet.traversed().newSurfaces, [])
    }
}
