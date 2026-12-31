internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
internal import DequeModule
internal import Encoding
internal import MemberwiseInit
package import OrderedCollections
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public enum TraversalOrder: String, CaseIterable, Codable, Sendable {
    case breadthFirst
    case depthFirst
}

public enum TraversalLimit: String, Codable, Hashable, Sendable {
    case nodes
    case depth
    case results
    case unavailable
    case edges
    case array
    case attributes
    case deadline
}

package struct Traversal<Node: Hashable & Sendable, Match: Sendable>: Sendable {
    @MemberwiseInit(.fileprivate) package struct Visit: Sendable {
        package let node: Node
        package let depth: Int
        package let isCandidate: Bool
        @Init(default: nil) package let childLimit: Int?
    }

    @MemberwiseInit(.package) package struct Reading: Sendable {
        @Init(default: [Node]()) package let children: [Node]
        @Init(default: false) package let isTruncated: Bool
        @Init(default: nil) package let match: Match?
        @Init(default: true) package let isComplete: Bool
        @Init(default: false) package let expired: Bool
    }

    private let levels: Int?
    private let countsBelow: Bool
    private let includesRoot: Bool
    private let order: TraversalOrder
    private let offset: Int
    private let end: Int
    private let budget: Int
    private var pending: Deque<Visit> = []
    private var minimumDepths: [Node: Int] = [:]
    private var found: [Match] = []
    private var cuts: OrderedSet<TraversalLimit>
    private var attempted = 0
    package private(set) var visited = 0

    package init(
        from starts: [Node], levels: Int?, countingBelow: Bool = true, order: TraversalOrder = .breadthFirst, offset: Int, limit: Int, budget: Int, cuts: OrderedSet<TraversalLimit> = [],
        includingRoot: Bool? = nil
    ) {
        let offset = max(0, offset)
        self.levels = levels.map { depth in max(0, depth) }
        (countsBelow, includesRoot, self.order, self.offset, self.budget, self.cuts) = (countingBelow, includingRoot ?? (levels == nil), order, offset, max(0, budget), cuts)
        end = offset + min(max(0, limit), Int.max - offset)
        insert(starts, at: 0)
        trim()
    }

    // --- [RESULTS]

    package var matches: ArraySlice<Match> { found.prefix(end).dropFirst(offset) }

    package var limits: [TraversalLimit] {
        switch found.count {
        case ..<end: cuts.elements
        case end where pending.isEmpty: cuts.elements
        default: cuts.union([.results]).elements
        }
    }

    // --- [VISITS]

    package func completed<Failure: Error>(maxConcurrent: Int = .max, by read: ([Visit]) async throws(Failure) -> [Reading?]) async throws(Failure) -> Self {
        var traversal = self
        while case let visits = traversal.next(maxWidth: max(1, maxConcurrent)), !visits.isEmpty, case let readings = try await read(visits), !Task.isCancelled {
            traversal.record(visits, readings: readings)
        }
        return traversal
    }

    fileprivate mutating func next(maxWidth: Int) -> [Visit] {
        let redundant = pending.prefix { visit in order == .depthFirst && minimumDepths[visit.node].map { $0 <= visit.depth } == true }.count
        pending.removeFirst(redundant)
        let room = budget - attempted
        let remaining = end - found.count
        let canEnqueue = pending.count < room && pending.first.map { visit in levels.map { visit.depth < $0 } == true } == true
        let width =
            switch order {
            case _ where Task.isCancelled || cuts.contains(.deadline): 0
            case .breadthFirst where !canEnqueue: maxWidth
            default: 1
            }
        let wave = Array(pending.prefix(max(0, min(room, remaining, width))))
        pending.removeFirst(wave.count)
        attempted += wave.count
        let queued = order == .breadthFirst ? pending.count : 0
        let capacity = max(0, budget - attempted - queued)
        return wave.map { visit in
            let limit =
                switch levels.map({ depth in depth - visit.depth }) {
                case let below? where below > 0: Optional(capacity)
                case 0? where countsBelow: Optional(0)
                default: Optional<Int>.none
                }
            let first = minimumDepths.updateValue(visit.depth, forKey: visit.node) == nil
            return Visit(node: visit.node, depth: visit.depth, isCandidate: visit.isCandidate && (order == .breadthFirst || first), childLimit: limit)
        }
    }

    fileprivate mutating func record(_ visits: [Visit], readings: [Reading?]) {
        let answers = zip(visits, readings).compactMap { visit, reading in reading.map { (visit: visit, reading: $0) } }
        let timely = answers.filter { !$0.reading.expired }
        let isComplete = visits.count == readings.count && answers.count == visits.count && timely.allSatisfy(\.reading.isComplete)
        visited += answers.count { !$0.reading.expired || $0.reading.match != nil }
        found += answers.filter(\.visit.isCandidate).compactMap(\.reading.match)
        timely.forEach { visit, reading in insert(reading.children, at: visit.depth + 1) }
        cuts.formUnion(timely.count < answers.count ? [.deadline] : [])
        trim(incomplete: !isComplete, truncatedAt: timely.filter(\.reading.isTruncated).map(\.visit.depth))
    }

    // --- [FRONTIER]

    private mutating func insert(_ nodes: [Node], at depth: Int) {
        let capacity = min(budget - attempted, Int.max - 1)
        let fresh = Array(nodes.lazy.uniqued().filter { [minimumDepths] node in minimumDepths[node].map { depth < $0 } ?? true }.prefix(capacity + 1))
        let visits = fresh.map { node in Visit(node: node, depth: depth, isCandidate: depth > 0 || includesRoot) }
        switch order {
        case .breadthFirst:
            minimumDepths.merge(fresh.map { ($0, depth) }, uniquingKeysWith: min)
            pending.append(contentsOf: visits)
        case .depthFirst: pending.prepend(contentsOf: visits)
        }
    }

    private mutating func trim(incomplete: Bool = false, truncatedAt depths: [Int] = []) {
        let excess = max(0, pending.count - (budget - attempted))
        pending.removeLast(excess)
        let limits: [(reason: TraversalLimit, reached: Bool)] = [(.unavailable, incomplete), (.depth, depths.contains { $0 == levels }), (.nodes, excess > 0 || depths.contains { $0 != levels })]
        cuts.formUnion(limits.lazy.filter(\.reached).map(\.reason))
    }
}

public struct TraversalSequence: AsyncSequence, Sendable {
    public enum Relationship: Sendable {
        case collection(NSAccessibility.Attribute)
        case element(NSAccessibility.Attribute)

        public static let children = Self.collection(.children)
        public static let parent = Self.element(.parent)

        fileprivate func page(from element: AXUIElement, limit: Int) throws(AccessibilityError) -> (slots: [Result<AXElementHandle, AccessibilityError>], truncated: Bool) {
            switch self {
            case .collection(let attribute): return try element.elementSlots(attribute, limit: limit)
            case .element(let attribute):
                let slot = try element.value(attribute).map(\.reference)
                let isCut = limit == 0 && slot?[case: \.success] != nil
                return (isCut ? [] : slot.map { [$0] } ?? [], isCut)
            }
        }
    }

    public enum Event: Sendable {
        case element(AccessibilityControl.Element, depth: Int)
        case failure(AccessibilityControl.Element, AccessibilityError)
        case limit(TraversalLimit)
    }

    public struct AsyncIterator: AsyncIteratorProtocol, Sendable {
        fileprivate var source: TraversalSequence
        private var expansion: Traversal<AccessibilityControl.Element, Never>.Visit?
        private var events: Deque<Event> = []
        private var isFinished = false

        fileprivate init(source: TraversalSequence) { self.source = source }

        public mutating func next(isolation _: isolated (any Actor)?) async throws(AccessibilityError) -> Event? {
            do throws(AccessibilityError) {
                while events.isEmpty, let reached = try await advance() { events.append(contentsOf: reached) }
                return try events.popFirst().map { event throws(AccessibilityError) in
                    try source.client.requireOpen()
                    return event
                }
            } catch {
                (expansion, events, isFinished) = (nil, [], true)
                throw error.located(file: source.file, line: source.line)
            }
        }

        private mutating func advance() async throws(AccessibilityError) -> [Event]? {
            switch (expansion.take(), isFinished) {
            case (let visit?, _): return try await expand(visit)
            case (nil, true): return nil
            case (nil, false):
                try source.client.requireOpen()
                switch source.traversal.next(maxWidth: 1).first {
                case let visit? where visit.isCandidate:
                    expansion = visit
                    return [.element(visit.node, depth: visit.depth)]
                case let visit?: return try await expand(visit)
                case nil:
                    isFinished = true
                    return source.traversal.limits.map(Event.limit)
                }
            }
        }

        private mutating func expand(_ visit: Traversal<AccessibilityControl.Element, Never>.Visit) async throws(AccessibilityError) -> [Event] {
            do throws(AccessibilityError) {
                let relation = source.relationship
                try source.client.requireOpen()
                let page: (slots: [Result<AXElementHandle, AccessibilityError>], truncated: Bool) =
                    switch visit.childLimit {
                    case let limit? where try await source.include(visit.node): try await visit.node.access { element throws(AccessibilityError) in try relation.page(from: element, limit: limit) }
                    default: ([], false)
                    }
                try source.client.requireOpen()
                let bindings = visit.node.bindings(for: OrderedSet(page.slots.compactMap { $0[case: \.success] }))
                let children = page.slots.map { slot in slot.flatMap { bindings[$0] ?? .failure(.missing) } }
                let failures = children.compactMap { $0[case: \.failure] }
                source.traversal.record([visit], readings: [.init(children: children.compactMap { $0[case: \.success] }, isTruncated: page.truncated, isComplete: failures.isEmpty)])
                return failures.map { .failure(visit.node, $0.located(file: source.file, line: source.line)) }
            } catch where error.cause != .cancelled {
                source.traversal.record([visit], readings: [nil])
                return [.failure(visit.node, error.located(file: source.file, line: source.line))]
            }
        }
    }

    fileprivate let client: AccessibilityClient
    fileprivate var traversal: Traversal<AccessibilityControl.Element, Never>
    fileprivate let relationship: Relationship
    fileprivate let include: @Sendable (AccessibilityControl.Element) async throws(AccessibilityError) -> Bool
    fileprivate let file: StaticString
    fileprivate let line: UInt

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(source: self) }

    package func firstReading<Value>(_ read: (Event) async throws(AccessibilityError) -> Value?) async throws(AccessibilityError) -> Value? {
        var events = makeAsyncIterator()
        var value: Value?
        while value == nil, let event = try await events.next(isolation: #isolation) { value = try await read(event) }
        return value
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {
    public func traverse(
        through relationship: TraversalSequence.Relationship = .children, depth: Int? = nil, order: TraversalOrder = .breadthFirst, includingRoot: Bool = false, budget: Int,
        descendingInto include: @escaping @Sendable (Element) async throws(AccessibilityError) -> Bool = { _ in true }, file: StaticString = #fileID, line: UInt = #line
    ) -> TraversalSequence {
        TraversalSequence(
            client: client, traversal: Traversal(from: [self], levels: depth ?? .max, order: order, offset: 0, limit: .max, budget: budget, includingRoot: includingRoot), relationship: relationship,
            include: include, file: file, line: line)
    }

    public func firstChild(withRole role: NSAccessibility.Role, budget: Int, file: StaticString = #fileID, line: UInt = #line) async throws(AccessibilityError) -> Element? {
        try await firstMatch(.role, equals: role.rawValue, depth: 1, budget: budget, file: file, line: line)
    }

    public func firstDescendant(
        identifiedBy identifier: String, through relationship: TraversalSequence.Relationship = .children, budget: Int, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> Element? { try await firstMatch(.identifier, equals: identifier, through: relationship, budget: budget, file: file, line: line) }

    public func firstAncestor<Match: Sendable>(
        reading request: ElementSnapshotRequest, includingRoot: Bool = false, budget: Int, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID,
        line: UInt = #line, _ select: @Sendable (ElementSnapshot<Element>) async throws(AccessibilityError) -> Match?
    ) async throws(AccessibilityError) -> Match? {
        let interval = requestTimeout(limitedTo: timeout)
        let end = ProcessRequests.deadline(after: interval, startingAt: client.currentInstant())
        let climbing = request.requiring(.parent)
        var seen: Set<Element> = []
        func read(_ element: Element?, requesting request: ElementSnapshotRequest) async throws(AccessibilityError) -> ElementSnapshot<Element>? {
            switch element.flatMap({ seen.insert($0).inserted ? $0 : nil }) {
            case nil: return nil
            case let target?:
                try AccessibilityError.require(seen.count <= budget, .incomplete(.nodes))
                try AccessibilityError.require(end.map { client.currentInstant() < $0 } ?? true, .system(.timedOut))
                return try await ProcessRequests.withDeadline(end) { () async throws(AccessibilityError) in try await target.snapshot(request, priority: priority, file: file, line: line) }
            }
        }
        func ascend(from sample: ElementSnapshot<Element>?) async throws(AccessibilityError) -> ElementSnapshot<Element>? {
            switch sample.map({ sample in Result { () throws(AccessibilityError) in try sample.value(\.parent) } }) {
            case nil: try await read(self, requesting: climbing)
            case .success(let parent)?: try await read(parent, requesting: climbing)
            case .failure(let error)? where error.cause == .accessibility(AccessibilityStatus(.noValue)): nil
            case .failure(let error)?: throw error
            }
        }
        func examine(_ sample: ElementSnapshot<Element>) async throws(AccessibilityError) -> Match? {
            let match = try await ProcessRequests.withDeadline(end) { () async throws(AccessibilityError) in try await select(sample) }
            try client.requireOpen()
            try AccessibilityError.require(end.map { client.currentInstant() < $0 } ?? true, .system(.timedOut))
            return match
        }
        do throws(AccessibilityError) {
            var sample = includingRoot ? nil : try await read(self, requesting: .init(attributes: [.parent], excludingProtectedContent: request.excludingProtectedContent))
            var match: Match?
            while match == nil, let ancestor = try await ascend(from: sample) { (sample, match) = (ancestor, try await examine(ancestor)) }
            return match
        } catch { throw error.located(file: file, line: line) }
    }

    private func firstMatch(
        _ attribute: NSAccessibility.Attribute, equals text: String, through relationship: TraversalSequence.Relationship = .children, depth: Int? = nil, budget: Int, file: StaticString, line: UInt
    ) async throws(AccessibilityError) -> Element? {
        let walk = TraversalSequence(
            client: client, traversal: Traversal(from: [self], levels: depth ?? .max, countingBelow: false, offset: 0, limit: .max, budget: budget), relationship: relationship, include: { _ in true },
            file: file, line: line)
        var failure: AccessibilityError?
        do throws(AccessibilityError) {
            let match = try await walk.firstReading { event async throws(AccessibilityError) -> Element? in
                do throws(AccessibilityError) {
                    switch event {
                    case .element(let element, _):
                        let value = try await element.access { raw throws(AccessibilityError) in try raw.value(attribute).map { value throws(AccessibilityError) in try value.text.required() } }
                        return value == text ? element : nil
                    case .failure(_, let error): throw error
                    case .limit(let limit): throw .incomplete(limit)
                    }
                } catch where error.cause != .cancelled {
                    failure = failure ?? error
                    return nil
                }
            }
            try client.requireOpen()
            try (match == nil ? failure : nil)?.raise()
            return match
        } catch { throw error.located(file: file, line: line) }
    }
}
