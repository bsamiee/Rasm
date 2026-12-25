internal import CustomDump
internal import OrderedCollections
internal import PropertyBased
internal import Testing

@testable internal import Automation

// --- [OPERATIONS] ----------------------------------------------------------------------

private struct Outline: Sendable {
    let children: [Int: [Int]]
    var unreadable: Set<Int> = []
    var incomplete: Set<Int> = []

    func walked(
        _ traversal: InterfaceQuery.Traversal<Int, Int>, matching isMatch: @escaping (Int) -> Bool = { _ in true }
    ) -> (traversal: InterfaceQuery.Traversal<Int, Int>, visits: [Int], waves: Int) {
        let waves: [(traversal: InterfaceQuery.Traversal<Int, Int>, visits: [Int])] = Array(
            sequence(state: traversal) { (traversal: inout InterfaceQuery.Traversal<Int, Int>) -> (traversal: InterfaceQuery.Traversal<Int, Int>, visits: [Int])? in
                let wave = traversal.next()
                traversal.record(wave.map { visit in (visit, reading(visit, matching: isMatch)) })
                return wave.isEmpty ? nil : (traversal, wave.map(\.node))
            })
        return (waves.last?.traversal ?? traversal, waves.flatMap(\.visits), waves.count)
    }

    private func reading(_ visit: InterfaceQuery.Traversal<Int, Int>.Visit, matching isMatch: (Int) -> Bool) -> InterfaceQuery.Traversal<Int, Int>.Reading? {
        let below = children[visit.node] ?? []
        return unreadable.contains(visit.node)
            ? nil
            : .init(
                children: visit.childLimit.map { limit in Array(below.prefix(limit)) } ?? [], isTruncated: visit.childLimit.map { limit in below.count > limit } ?? false,
                match: visit.isCandidate && isMatch(visit.node) ? visit.node : nil, isComplete: !incomplete.contains(visit.node))
    }
}

private func traversal(
    from starts: [Int] = [0], levels: Int? = .max, countingBelow: Bool = true, order: InterfaceQuery.Order = .breadthFirst, offset: Int = 0, limit: Int = 100, budget: Int = 100
) -> InterfaceQuery.Traversal<Int, Int> { .init(from: starts, levels: levels, countingBelow: countingBelow, order: order, offset: offset, limit: limit, budget: budget) }

// --- [FIXTURES] ------------------------------------------------------------------------

private let family = Outline(children: [0: [1, 2], 1: [3, 4], 2: [5], 5: [6]])

// --- [TESTS] ---------------------------------------------------------------------------

struct QueryTraversalTests {
    @Test(arguments: [(InterfaceQuery.Order.breadthFirst, [1, 2, 3, 4, 5, 6]), (.depthFirst, [1, 3, 4, 2, 5, 6])]) func listsDescendantsInTheOrderAsked(order: InterfaceQuery.Order, expected: [Int]) {
        let walked = family.walked(traversal(order: order))
        expectNoDifference(Array(walked.traversal.matches), expected)
        expectNoDifference(walked.traversal.limits, [])
    }

    @Test func listsTheStartAloneWithoutReadingItsChildren() {
        let walked = family.walked(traversal(levels: nil))
        expectNoDifference(Array(walked.traversal.matches), [0])
        expectNoDifference(walked.traversal.visited, 1)
        expectNoDifference(walked.traversal.limits, [])
    }

    @Test(arguments: [(0, true, [], [InterfaceQuery.Results.Limit.depth]), (1, true, [1, 2], [.depth]), (1, false, [1, 2], []), (3, true, [1, 2, 3, 4, 5, 6], [])])
    func statesTheDepthItStoppedAtOnlyWhereElementsLieBelow(levels: Int, countingBelow: Bool, expected: [Int], limits: [InterfaceQuery.Results.Limit]) {
        let walked = family.walked(traversal(levels: levels, countingBelow: countingBelow))
        expectNoDifference(Array(walked.traversal.matches), expected)
        expectNoDifference(walked.traversal.limits, limits)
    }

    @Test(arguments: InterfaceQuery.Order.allCases) func reachesAnElementAgainThroughAShorterPathToReadBelowIt(order: InterfaceQuery.Order) {
        let shared = Outline(children: [0: [1, 5], 1: [2], 2: [3], 3: [4], 5: [3]])
        let walked = shared.walked(traversal(levels: 3, order: order))
        expectNoDifference(Set(walked.traversal.matches), [1, 2, 3, 4, 5])
        expectNoDifference(walked.traversal.matches.count, 5)
    }

    @Test(arguments: InterfaceQuery.Order.allCases) func endsOnACycle(order: InterfaceQuery.Order) {
        let walked = Outline(children: [0: [1], 1: [2, 1], 2: [0, 1]]).walked(traversal(order: order))
        expectNoDifference(Array(walked.traversal.matches), [1, 2])
    }

    @Test(arguments: [(2, 2, [3, 4], [InterfaceQuery.Results.Limit.results]), (4, 2, [5, 6], []), (5, 9, [6], []), (0, 6, [1, 2, 3, 4, 5, 6], []), (.max, .max, [], [])])
    func pagesMatchesAndStatesWhetherMoreFollow(offset: Int, limit: Int, expected: [Int], limits: [InterfaceQuery.Results.Limit]) {
        let walked = family.walked(traversal(offset: offset, limit: limit))
        expectNoDifference(Array(walked.traversal.matches), expected)
        expectNoDifference(walked.traversal.limits, limits)
    }

    @Test(arguments: InterfaceQuery.Order.allCases) func neverReadsPastItsBudget(order: InterfaceQuery.Order) {
        let wide = Outline(children: [0: Array(1...50)])
        let walked = wide.walked(traversal(order: order, budget: 20))
        expectNoDifference(walked.visits.count, 20)
        expectNoDifference(Array(walked.traversal.matches), Array(1...19))
        expectNoDifference(walked.traversal.limits, [.nodes])
        let filled = Outline(children: [0: [1, 2], 1: Array(3...12), 2: Array(13...22)]).walked(traversal(order: order, budget: 15))
        expectNoDifference(filled.visits.count, 15)
        expectNoDifference(filled.traversal.limits, [.nodes])
    }

    @Test func statesAnUnreadElementAndKeepsTheRest() {
        expectNoDifference(Outline(children: family.children, unreadable: [1]).walked(traversal()).traversal.limits, [.unavailable])
        let refused = Outline(children: family.children, incomplete: [1]).walked(traversal())
        expectNoDifference(refused.traversal.limits, [.unavailable])
        expectNoDifference(Array(refused.traversal.matches), [1, 2, 3, 4, 5, 6])
    }

    @Test func readsAheadInWavesNoWiderThanTheMatchesStillWanted() {
        let wide = Outline(children: [0: Array(1...90)])
        let walked = wide.walked(traversal(limit: 1), matching: { node in node == 1 })
        expectNoDifference(walked.visits.count, 9)
        expectNoDifference(walked.waves, 2)
    }

    @Test func findsEveryElementOnceWhateverTheOrder() async {
        await propertyCheck(
            input: Gen.int(in: 0...40).array(of: 0...60),
            perform: { parents in
                let children = Dictionary(grouping: parents.indices, by: { index in min(parents[index], index) }).mapValues { indices in indices.map { index in index + 1 } }
                let outline = Outline(children: children)
                let walks = InterfaceQuery.Order.allCases.map { order in outline.walked(traversal(order: order)).traversal }
                walks.forEach { walk in expectNoDifference(walk.matches.sorted(), Array(parents.indices.map { index in index + 1 })) }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func throwsTheFailureItsReaderThrows() async {
        struct Unreachable: Error, Equatable { let nodes: [Int] }
        await #expect(throws: Unreachable(nodes: [0])) { try await traversal().completed { visits async throws(Unreachable) in throw Unreachable(nodes: visits.map(\.node)) } }
    }

    @Test func readsNothingInACancelledTask() async {
        let ended = await Task {
            unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
            return await traversal().completed { visits in visits.map { visit in .init(children: [visit.node + 1], match: visit.node) } }
        }.value
        expectNoDifference(ended.visited, 0)
    }

    @Test func handsItsReaderAWaveAtATime() async {
        let walked = await traversal(limit: 3).completed { visits in visits.map { visit in .init(children: visit.node == 0 ? [1, 2, 3] : [], match: visit.isCandidate ? visit.node : nil) } }
        expectNoDifference(Array(walked.matches), [1, 2, 3])
        expectNoDifference(walked.visited, 4)
    }
}
