internal import AppKit
internal import CustomDump
internal import Foundation
internal import PropertyBased
internal import Testing
internal import os

@testable internal import AccessibilityControl

// --- [FIXTURES] ------------------------------------------------------------------------

private let roots = Traversal<Int, Int>(from: [1, 2, 3], levels: nil, offset: 0, limit: .max, budget: 3)

private func traverse(
    _ children: [Int: [Int]] = [0: [1, 2], 1: [3, 4], 2: [5], 5: [6]], levels: Int? = .max, countingBelow: Bool = true, order: TraversalOrder = .breadthFirst, offset: Int = 0, limit: Int = .max,
    budget: Int = 100, unreadable: Set<Int> = [], incomplete: Set<Int> = [], matching isMatch: (Int) -> Bool = { _ in true }, onBatch: (Int) -> Void = { _ in }
) async -> Traversal<Int, Int> {
    await Traversal<Int, Int>(from: [0], levels: levels, countingBelow: countingBelow, order: order, offset: offset, limit: limit, budget: budget).completed { visits in
        onBatch(visits.count)
        return visits.map { visit -> Traversal<Int, Int>.Reading? in
            switch visit.node {
            case let node where unreadable.contains(node): return nil
            case let node:
                let below = children[node, default: []]
                let (page, truncated) = visit.childLimit.map { (Array(below.prefix($0)), below.count > $0) } ?? ([], false)
                let match: Int? =
                    switch visit.isCandidate && isMatch(node) {
                    case true: node
                    case false: nil
                    }
                return .init(children: page, isTruncated: truncated, match: match, isComplete: !incomplete.contains(node))
            }
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct TraversalTests {

    // --- [ORDER]

    @Test(arguments: [(TraversalOrder.breadthFirst, [1, 2, 3, 4]), (.depthFirst, [1, 2, 4, 3])]) func aSharedDescendantAppearsAtItsFirstVisitEvenWhenAlreadyQueuedAsASibling(
        order: TraversalOrder, expected: [Int]
    ) async {
        let result = await traverse([0: [1, 2], 1: [2, 3], 2: [4]], order: order)
        expectNoDifference(Array(result.matches), expected)
        #expect(result.limits.isEmpty)
    }

    @Test func listsTheStartAloneWithoutReadingItsChildren() async {
        let result = await traverse(levels: nil)
        expectNoDifference(result.matches, [0])
        #expect(result.visited == 1)
        #expect(result.limits.isEmpty)
    }

    @Test(arguments: TraversalOrder.allCases) func findsEveryElementOnceWhateverTheOrder(order: TraversalOrder) async {
        await propertyCheck(
            input: Gen.int(in: 0...40).array(of: 0...60),
            perform: { parents in
                let children = Dictionary(grouping: parents.enumerated(), by: { min($0.offset, $0.element) }).mapValues { siblings in siblings.map { $0.offset + 1 } }
                let result = await traverse(children, order: order)
                expectNoDifference(result.matches.sorted(), parents.indices.map { $0 + 1 })
                #expect(result.visited == parents.count + 1)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: TraversalOrder.allCases) func endsOnACycle(order: TraversalOrder) async {
        let result = await traverse([0: [1], 1: [2, 1], 2: [0, 1]], order: order)
        expectNoDifference(result.matches, [1, 2])
        #expect(result.visited == 3)
        #expect(result.limits.isEmpty)
    }

    // --- [DEPTH]

    @Test(arguments: [(0, true, [], [TraversalLimit.depth]), (1, true, [1, 2], [.depth]), (1, false, [1, 2], []), (3, true, [1, 2, 3, 4, 5, 6], [])])
    func statesTheDepthItStoppedAtOnlyWhereElementsLieBelow(levels: Int, countingBelow: Bool, expected: [Int], limits: [TraversalLimit]) async {
        let result = await traverse(levels: levels, countingBelow: countingBelow)
        expectNoDifference(Array(result.matches), expected)
        expectNoDifference(result.limits, limits)
    }

    @Test(arguments: TraversalOrder.allCases) func reachesAnElementAgainThroughAShorterPathToReadBelowIt(order: TraversalOrder) async {
        let result = await traverse([0: [1, 5], 1: [2], 2: [3], 3: [4], 5: [3]], levels: 3, order: order)
        expectNoDifference(result.matches.sorted(), [1, 2, 3, 4, 5])
    }

    // --- [PAGINATION]

    @Test(arguments: [(2, 2, [3, 4], [TraversalLimit.results]), (4, 2, [5, 6], []), (5, 9, [6], []), (0, 6, [1, 2, 3, 4, 5, 6], []), (.max, .max, [], [])]) func pagesMatchesAndStatesWhetherMoreFollow(
        offset: Int, limit: Int, expected: [Int], limits: [TraversalLimit]
    ) async {
        let result = await traverse(offset: offset, limit: limit)
        expectNoDifference(Array(result.matches), expected)
        expectNoDifference(result.limits, limits)
    }

    @Test func stopsAfterTheBatchThatFillsThePage() async {
        let children = Array(1...90)
        let result = await confirmation(expectedCount: 2) { batch in
            await traverse(
                [0: children], limit: 1, matching: { $0 == children.first },
                onBatch: { width in
                    batch()
                    #expect(width < children.count)
                })
        }
        expectNoDifference(result.matches, [1])
        expectNoDifference(result.limits, [.results])
    }

    // --- [LIMITS]

    @Test(arguments: [(TraversalOrder.breadthFirst, Array(1...14), [1]), (.depthFirst, [1] + Array(3...12) + [2, 13, 14], [1, 4])]) func successfulAndFailedReadsSpendTheBudget(
        order: TraversalOrder, queued: [Int], partial: [Int]
    ) async {
        func read(_ children: [Int: [Int]], budget: Int, unreadable: Set<Int> = [], matches: [Int], limits: Set<TraversalLimit> = [.nodes]) async {
            let result = await confirmation(expectedCount: budget) { await traverse(children, order: order, budget: budget, unreadable: unreadable, onBatch: $0.confirm) }
            expectNoDifference(Array(result.matches), matches)
            #expect(result.visited == matches.count + 1)
            expectNoDifference(Set(result.limits), limits)
        }
        await read([0: Array(1...50)], budget: 20, matches: Array(1...19))
        await read([0: [1, 2], 1: Array(3...12), 2: Array(13...22)], budget: 15, matches: queued)
        await read([0: [1, 2], 1: [3, 4], 4: [5]], budget: 4, unreadable: [2, 3], matches: partial, limits: [.nodes, .unavailable])
    }

    @Test func statesAnUnreadElementAndKeepsTheRest() async {
        let missed = await traverse(unreadable: [1])
        expectNoDifference(missed.limits, [.unavailable])
        expectNoDifference(missed.matches, [2, 5, 6])
        let refused = await traverse(incomplete: [1])
        expectNoDifference(refused.limits, [.unavailable])
        expectNoDifference(refused.matches, [1, 2, 3, 4, 5, 6])
    }

    // --- [ITERATION]

    @Test func eachIteratorDefersExpansionUntilTheElementAfterTheRootIsRequested() async throws {
        let client = AccessibilityClient()
        defer { await client.finish() }
        let root = client.systemWide
        let expansions = OSAllocatedUnfairLock(initialState: 0)
        let tree = root.traverse(includingRoot: true, budget: 2) { _ in
            expansions.withLock { $0 += 1 }
            return false
        }
        var first = tree.makeAsyncIterator()
        var second = tree.makeAsyncIterator()
        let starts = try await [first.next(isolation: #isolation), second.next(isolation: #isolation)]
        #expect(diff(starts, [.element(root, depth: 0), .element(root, depth: 0)]) == nil)
        expectNoDifference(expansions.withLock(\.self), 0)
        let tail = try await [second.next(isolation: #isolation), second.next(isolation: #isolation)]
        #expect(tail.allSatisfy { $0 == nil })
        expectNoDifference(expansions.withLock(\.self), 1)
    }

    // --- [FAILURES]

    @Test func throwsTheFailureItsReaderThrows() async {
        struct Unreachable: Error, Equatable { let nodes: [Int] }
        await #expect(throws: Unreachable(nodes: [1, 2, 3])) { try await roots.completed { visits async throws(Unreachable) in throw Unreachable(nodes: visits.map(\.node)) } }
    }

    @Test func readsNothingInACancelledTask() async {
        await confirmation(expectedCount: 0) { read in
            await withDiscardingTaskGroup { group in
                group.cancelAll()
                group.addTask { _ = await traverse(onBatch: read.confirm) }
            }
        }
    }

    @Test func aShortReplyPreservesTheSuccessfulPrefixAndReportsTheMissingRead() async {
        let result = await roots.completed { visits in visits.dropLast().map { .init(match: $0.node) } }
        expectNoDifference(result.matches, [1, 2])
        #expect(result.visited == 2)
        expectNoDifference(result.limits, [.unavailable])
    }

    // --- [XML_EXPORT]

    @Test func metadataPreservesGraphReferencesAndCountsWithoutNamesOrActionDescriptions() throws {
        let title = "Olivia & <Andrea>"
        let custom = NSAccessibility.Action(rawValue: "Name:\(title)\nTarget:0x600\nSelector:open:")
        let privateText = "A private answer"
        let protected = Hierarchy<Int>.Node(
            id: 9, depth: 1, source: .element,
            fields: [.init(name: .containsProtectedContent, observation: .value(.bool(value: true))), .init(name: .value, observation: .value(.text(value: privateText)))],
            edges: [.init(attribute: .children, elements: [7], count: 1)], metadata: .init(actions: .success([custom]), descriptions: [custom: .success(privateText)]), error: nil, limits: [])
        let failure = AccessibilityStatus(.failure)
        let node = Hierarchy<Int>.Node(
            id: 7, depth: 0, source: .bulk, fields: [.init(name: .title, observation: .value(.text(value: title))), .init(name: .value, observation: .missing)],
            edges: [.init(attribute: .children, elements: [7, nil, protected.id], count: 4, offset: 1)],
            metadata: .init(actions: .success([.press, custom]), descriptions: [.press: .success(title), custom: .success(title)], parameterizedAttributeNames: .failure(.unanswered)),
            error: .accessibility(failure), limits: [.array])
        let graph = Hierarchy(root: node.id, nodes: [protected, node], limits: [.array])
        func export(_ content: Hierarchy<Int>.XMLContent) throws -> XMLDocument {
            var output = ""
            try graph.writeXML(to: &output, content: content)
            return try XMLDocument(xmlString: output)
        }
        func values(_ path: String, in document: XMLDocument) throws -> [String] { try document.nodes(forXPath: path).compactMap(\.stringValue) }
        let full = try export(.all)
        expectNoDifference(try values("//element[@depth='0']/attribute/@state", in: full), ["value", "missing"])
        expectNoDifference(try values("//action", in: full), [title, title])
        #expect(!full.xmlString.contains(privateText))
        let metadata = try export(.metadata)
        let ids = try values("//element/@id", in: metadata)
        #expect(ids.count == 2 && ids.first != ids.last)
        expectNoDifference(metadata.rootElement()?.attribute(forName: "root")?.stringValue, ids.first)
        expectNoDifference(try values("//relationship/@count", in: metadata), ["4"])
        expectNoDifference(try values("//relationship/@offset", in: metadata), ["1"])
        expectNoDifference(try values("//error/@operation", in: metadata), ["parameterizedAttributes"])
        expectNoDifference(try values("//error/@code", in: metadata), [String(failure.code.rawValue)])
        #expect((failure as NSError).code == Int(failure.code.rawValue))
        #expect(try values("//error/text()", in: metadata).isEmpty)
        expectNoDifference(try values("//reference/@id", in: metadata), ids)
        expectNoDifference(try values("//reference[2]/@state", in: metadata), ["unresolved"])
        expectNoDifference(try values("//action/@name", in: metadata), [NSAccessibility.Action.press.rawValue])
        expectNoDifference(try values("//attribute/@name", in: metadata), [NSAccessibility.Attribute.containsProtectedContent.rawValue])
        #expect(try values("//action/text()", in: metadata).isEmpty)
        #expect(!metadata.xmlString.contains("Olivia"))
        #expect(!metadata.xmlString.contains(privateText))
    }
}
