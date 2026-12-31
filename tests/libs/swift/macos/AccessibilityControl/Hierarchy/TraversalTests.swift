internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
@unsafe @preconcurrency internal import CoreFoundation
internal import CustomDump
internal import Foundation
internal import Processes
internal import PropertyBased
internal import TestSupport
internal import Testing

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
                let match: Int? = visit.isCandidate && isMatch(node) ? node : nil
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

    @Test(arguments: [(TraversalOrder.breadthFirst, [1, 5, 2, 3, 4]), (.depthFirst, [1, 2, 3, 5, 4])]) func aShorterPathReadsBelowAnElementWithoutListingItAgain(
        order: TraversalOrder, expected: [Int]
    ) async {
        let result = await traverse([0: [1, 5], 1: [2], 2: [3], 3: [4], 5: [3]], levels: 3, order: order)
        expectNoDifference(Array(result.matches), expected)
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
        let client = AccessibilityClient(clock: HeldClock.stopped, calls: .synthetic(ProcessInstance(pid: .max, started: 1)))
        defer { await client.finish() }
        let root = client.systemWide
        let expansions = Recorded<Element>()
        let tree = root.traverse(includingRoot: true, budget: 2) { element in
            expansions.append(element)
            return false
        }
        var first = tree.makeAsyncIterator()
        var second = tree.makeAsyncIterator()
        let opening = try await first.next(isolation: #isolation)
        let other = try await second.next(isolation: #isolation)
        #expect(diff([opening, other], [.element(root, depth: 0), .element(root, depth: 0)]) == nil)
        #expect(expansions.elements.isEmpty)
        let end = try await second.next(isolation: #isolation)
        let past = try await second.next(isolation: #isolation)
        #expect(end == nil)
        #expect(past == nil)
        #expect(expansions.elements == [root])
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

    @Test func anAnswerPastTheDeadlineKeepsItsNeighbors() async {
        let result = await roots.completed { visits in visits.map { visit in .init(match: visit.node == 2 ? nil : visit.node, expired: visit.node == 2) } }
        expectNoDifference(result.matches, [1, 3])
        #expect(result.visited == 2)
        expectNoDifference(result.limits, [.deadline])
    }

    // --- [ANCESTORS]

    @Test(
        arguments: [
            (.window, 4, .failure, .success(2)), (.sheet, 4, .failure, .failure(.accessibility(AccessibilityStatus(.failure)))), (.sheet, 4, .noValue, .success(nil)),
            (.window, 2, .failure, .failure(.incomplete(.nodes)))
        ] as [(NSAccessibility.Role, Int, AXError, Result<Int?, AccessibilityError>)]) func aClimbFailsOnlyOnAnEdgeItHasToCross(
            role: NSAccessibility.Role, budget: Int, top: AXError, expected: Result<Int?, AccessibilityError>
        ) async throws
    {
        let process = ProcessInstance(pid: 701, started: 100)
        let chain = (801...803).map { number in AXElementHandle(ProcessRequests(pid: number).application) }
        let roles: [NSAccessibility.Role] = [.button, .group, .window]
        var calls = HostCalls.synthetic(process)
        calls.copyAttributes = { element, names, output in
            let index = chain.firstIndex(of: AXElementHandle(element)) ?? 0
            let parent: AnyObject? = chain.indices.contains(index + 1) ? chain[index + 1].element : AXValue.encode(top)
            output =
                (names as? [String] ?? []).map { name -> AnyObject in
                    switch NSAccessibility.Attribute(rawValue: name) {
                    case .role: roles[index].rawValue as NSString
                    default: parent ?? NSNull()
                    }
                } as CFArray
            return .success
        }
        let client = AccessibilityClient(clock: HeldClock.stopped, calls: calls)
        defer { await client.finish() }
        let control = try client.bind(chain[0].element)
        let found = await Result { () async throws(AccessibilityError) in
            try await control.firstAncestor(reading: .init(attributes: [.role]), budget: budget) { ancestor in ancestor.role == role ? ancestor.id : nil }
        }
        expectNoDifference(found.map { ancestor in ancestor.flatMap { chain.firstIndex(of: AXElementHandle($0.rawValue)) } }.mapError(\.cause), expected)
    }

    // --- [XML_EXPORT]

    @Test func metadataPreservesGraphReferencesAndCountsWithoutNamesOrActionDescriptions() throws {
        let title = "Olivia & <Andrea>"
        let custom = NSAccessibility.Action(rawValue: "Name:\(title)\nTarget:0x600\nSelector:open:")
        let privateText = "A private answer"
        let protected = Hierarchy<Int>.Node(
            snapshot: ElementSnapshot(
                id: 9,
                observations: [
                    .init(name: .containsProtectedContent, observation: .value(.bool(value: true))), .init(name: .value, observation: .value(.text(value: privateText))),
                    .init(name: .children, observation: .value(.list(values: [.element(id: 7)])), count: 1)
                ], metadata: .init(actions: .success([custom]), descriptions: [custom: .success(privateText)])), depth: 1, source: .element, relationships: [.children], error: nil, limits: [])
        let failure = AccessibilityStatus(.failure)
        let node = Hierarchy<Int>.Node(
            snapshot: ElementSnapshot(
                id: 7,
                observations: [
                    .init(name: .title, observation: .value(.text(value: title))), .init(name: .value, observation: .missing),
                    .init(name: .children, observation: .value(.list(values: [.element(id: 7), .unresolved, .element(id: protected.id)])), count: 4, offset: 1)
                ], metadata: .init(actions: .success([.press, custom]), descriptions: [.press: .success(title), custom: .success(title)], parameterizedAttributeNames: .failure(.unanswered))),
            depth: 0, source: .bulk, relationships: [.children], error: .accessibility(failure), limits: [.array])
        let graph = Hierarchy(root: node.id, nodes: [protected, node], limits: [.array])
        func export(_ content: Hierarchy<Int>.XMLContent) throws -> XMLDocument {
            var output = ""
            try graph.writeXML(to: &output, content: content)
            return try XMLDocument(xmlString: output)
        }
        func values(_ path: String, in document: XMLDocument) throws -> [String] { try document.nodes(forXPath: path).compactMap(\.stringValue) }
        let full = try export(.all)
        expectNoDifference(try values("//element[@depth='0']/attribute/@state", in: full), ["value", "missing", "value"])
        expectNoDifference(try values("//action", in: full), [title, title])
        #expect(!full.xmlString.contains(privateText))
        let unprotected = try export(.unprotected)
        #expect(try values("//reference/@id", in: unprotected).isEmpty)
        #expect(!unprotected.xmlString.contains("Olivia"))
        #expect(!unprotected.xmlString.contains(privateText))
        let metadata = try export(.metadata)
        let ids = try values("//element/@id", in: metadata)
        #expect(ids.count == 2)
        #expect(ids.first != ids.last)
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
        expectNoDifference(try values("//attribute/@name", in: metadata), [NSAccessibility.Attribute.children.rawValue, NSAccessibility.Attribute.containsProtectedContent.rawValue])
        #expect(try values("//action/text()", in: metadata).isEmpty)
        #expect(!metadata.xmlString.contains("Olivia"))
        #expect(!metadata.xmlString.contains(privateText))
    }
}
