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
        (countsBelow, self.order, self.offset, self.budget, self.cuts) = (countingBelow, order, offset, max(0, budget), cuts)
        end = offset + min(max(0, limit), Int.max - offset)
        let includesRoot = includingRoot ?? (levels == nil)
        insert(starts.lazy.map { Visit(node: $0, depth: 0, isCandidate: includesRoot) })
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
        let breadthFirst = order == .breadthFirst
        let redundant = breadthFirst ? 0 : pending.prefix { visit in minimumDepths[visit.node].map { $0 <= visit.depth } == true }.count
        pending.removeFirst(redundant)
        let room = budget - attempted
        let remaining = end - found.count
        let canEnqueue = pending.count < room && pending.first.map { visit in levels.map { visit.depth < $0 } == true } == true
        let batch = breadthFirst && !canEnqueue ? maxWidth : 1
        let width = Task.isCancelled || cuts.contains(.deadline) ? 0 : batch
        let count = max(0, min(pending.count, room, remaining, width))
        attempted += count
        let queued = breadthFirst ? pending.count - count : 0
        let capacity = max(0, budget - attempted - queued)
        let visits = pending.prefix(count).map { visit in
            let limit =
                switch levels.map({ depth in depth - visit.depth }) {
                case let below? where below > 0: Optional(capacity)
                case 0? where countsBelow: Optional(0)
                default: Optional<Int>.none
                }
            let first = breadthFirst || minimumDepths.updateValue(visit.depth, forKey: visit.node) == nil
            return Visit(node: visit.node, depth: visit.depth, isCandidate: visit.isCandidate && first, childLimit: limit)
        }
        pending.removeFirst(count)
        return visits
    }

    fileprivate mutating func record(_ visits: [Visit], readings: [Reading?]) {
        let answers = zip(visits, readings).compactMap { visit, reading in reading.map { (visit: visit, reading: $0) } }
        let timely = answers.lazy.filter { !$0.reading.expired }
        let isComplete = visits.count == readings.count && answers.count == visits.count && answers.allSatisfy(\.reading.isComplete)
        visited += answers.count { !$0.reading.expired || $0.reading.match != nil }
        found.append(contentsOf: answers.lazy.compactMap { $0.visit.isCandidate ? $0.reading.match : nil })
        let depths: [Int] = timely.compactMap { visit, reading in
            let crossesBoundary = visit.depth == levels && reading.children.contains { minimumDepths[$0] == nil }
            return reading.isTruncated || crossesBoundary ? visit.depth : nil
        }
        let deeper = timely.filter { [levels] in $0.visit.depth != levels }
        insert(deeper.flatMap { visit, reading in reading.children.lazy.map { Visit(node: $0, depth: visit.depth + 1, isCandidate: true) } })
        cuts.formUnion(answers.contains(where: \.reading.expired) ? [.deadline] : [])
        trim(incomplete: !isComplete, truncatedAt: depths)
    }

    // --- [FRONTIER]

    private mutating func insert(_ candidates: some Sequence<Visit>) {
        let capacity = min(budget - attempted, Int.max - 1)
        let visits = Array(candidates.lazy.uniqued(on: \.node).filter { [minimumDepths] visit in minimumDepths[visit.node].map { visit.depth < $0 } ?? true }.prefix(capacity + 1))
        switch order {
        case .breadthFirst:
            minimumDepths.merge(visits.lazy.map { ($0.node, $0.depth) }, uniquingKeysWith: min)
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
            case .element(let attribute): return (try element.value(attribute).map { [$0.reference] } ?? [], false)
            }
        }
    }

    public enum Event: Sendable {
        case element(AccessibilityControl.Element, depth: Int)
        case failure(AccessibilityControl.Element, AccessibilityError)
        case limit(TraversalLimit)
    }

    public struct AsyncIterator: AsyncIteratorProtocol, Sendable {
        private var source: TraversalSequence
        private let end: ContinuousClock.Instant?
        private var expansion: Traversal<AccessibilityControl.Element, Never>.Visit?
        private var events: ArraySlice<Event> = []
        private var isFinished = false

        fileprivate init(source: TraversalSequence) {
            self.source = source
            end = ProcessRequests.traversalDeadline(after: source.timeout, startingAt: source.client.currentInstant())
        }

        fileprivate var deadline: ContinuousClock.Instant? { ProcessRequests.earlier(end, ProcessRequests.deadline) }
        fileprivate var hasExpired: Bool { deadline.map { source.client.currentInstant() >= $0 } == true }

        public mutating func next(isolation _: isolated (any Actor)?) async throws(AccessibilityError) -> Event? {
            do throws(AccessibilityError) {
                while events.isEmpty, !isFinished { events = try await advance()[...] }
                return try events.popFirst().map { event throws(AccessibilityError) in
                    try source.client.requireOpen()
                    return event
                }
            } catch {
                (expansion, events, isFinished) = (nil, [], true)
                throw error
            }
        }

        private mutating func advance() async throws(AccessibilityError) -> [Event] {
            try source.client.requireOpen()
            let deferred = expansion.take()
            let expired = hasExpired
            let next = expired ? nil : deferred ?? source.traversal.next(maxWidth: 1).first
            switch next {
            case let visit? where deferred == nil && visit.isCandidate:
                expansion = visit
                return [.element(visit.node, depth: visit.depth)]
            case let visit?: return try await expand(visit)
            case nil:
                try AccessibilityError.require((source.timeout ?? .zero) >= .zero, .init(.illegalArgument))
                isFinished = true
                return source.traversal.limits.map(Event.limit) + (expired ? [.limit(.deadline)] : [])
            }
        }

        private mutating func expand(_ visit: Traversal<AccessibilityControl.Element, Never>.Visit) async throws(AccessibilityError) -> [Event] {
            let (relation, include) = (source.relationship, source.include)
            var started: ContinuousClock.Instant?
            do throws(AccessibilityError) {
                let page = try await ProcessRequests.withDeadline(deadline) { () async throws(AccessibilityError) -> (slots: [Result<AXElementHandle, AccessibilityError>], truncated: Bool) in
                    switch visit.childLimit {
                    case let limit? where try await include(visit.node):
                        started = visit.node.client.currentInstant()
                        return try await visit.node.access(startingAt: started) { element throws(AccessibilityError) in try relation.page(from: element, limit: limit) }
                    case .some, nil: return ([], false)
                    }
                }
                try source.client.requireOpen()
                let bindings = visit.node.bindings(for: OrderedSet(page.slots.lazy.compactMap(\.success)), until: deadline)
                let expired = hasExpired
                let children = page.slots.compactMap { slot -> Result<AccessibilityControl.Element, AccessibilityError>? in
                    switch slot {
                    case .success(let handle): bindings[handle]
                    case .failure(let error): .failure(error)
                    }
                }
                let failures = children.compactMap(\.failure)
                source.traversal.record([visit], readings: [.init(children: expired ? [] : children.compactMap(\.success), isTruncated: !expired && page.truncated, isComplete: failures.isEmpty)])
                return failures.map { .failure(visit.node, $0) }
            } catch where error == .system(.timedOut) && hasExpired && started.map({ visit.node.expires(with: deadline, startingAt: $0) }) != false { return [] } catch where error != .cancelled {
                source.traversal.record([visit], readings: [nil])
                return [.failure(visit.node, error)]
            }
        }
    }

    fileprivate let client: AccessibilityClient
    fileprivate var traversal: Traversal<AccessibilityControl.Element, Never>
    fileprivate let relationship: Relationship
    fileprivate let timeout: Duration?
    fileprivate let include: @Sendable (AccessibilityControl.Element) async throws(AccessibilityError) -> Bool

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(source: self) }

    package func firstReading<Value>(_ read: (Event) async throws(AccessibilityError) -> Value?) async throws(AccessibilityError) -> Value? {
        var events = makeAsyncIterator()
        return try await ProcessRequests.withDeadline(events.deadline) { () async throws(AccessibilityError) in
            var value: Value?
            while value == nil, let event = try await events.next(isolation: #isolation), !events.hasExpired { value = try await read(event) }
            try client.requireOpen()
            try AccessibilityError.require(!events.hasExpired, .system(.timedOut))
            return value
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessRequests {
    static func traversalDeadline(after timeout: Duration?, startingAt start: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        earlier(deadline, timeout.map { start.advanced(by: max(.zero, $0)) })
    }
}

extension Element {
    func expires(with deadline: ContinuousClock.Instant?, startingAt start: ContinuousClock.Instant) -> Bool {
        let own = requestTimeout()
        return deadline.map { own == .zero || $0 <= start.advanced(by: own) } == true
    }

    public func traverse(
        through relationship: TraversalSequence.Relationship = .children, depth: Int? = nil, reportingDepthLimit: Bool = true, order: TraversalOrder = .breadthFirst, includingRoot: Bool = false,
        budget: Int, timeout: Duration? = nil, descendingInto include: @escaping @Sendable (Element) async throws(AccessibilityError) -> Bool = { _ in true }
    ) -> TraversalSequence {
        TraversalSequence(
            client: client,
            traversal: Traversal(from: [self], levels: depth ?? .max, countingBelow: reportingDepthLimit, order: order, offset: 0, limit: .max, budget: budget, includingRoot: includingRoot),
            relationship: relationship, timeout: timeout, include: include)
    }

    public func firstAncestor<Match: Sendable>(
        reading request: ElementSnapshotRequest, includingRoot: Bool = false, budget: Int, _ select: @Sendable (ElementSnapshot<Element>) async throws(AccessibilityError) -> Match?
    ) async throws(AccessibilityError) -> Match? {
        let (start, interval) = (client.currentInstant(), requestTimeout())
        let climbing = request.requiring(.parent)
        let root = ElementSnapshotRequest(attributes: [], options: request.options, retryingOmissions: request.retryingOmissions, excludingProtectedContent: request.excludingProtectedContent)
            .requiring(.parent)
        func requireActive() throws(AccessibilityError) {
            try client.requireOpen()
            try client.requireTime(interval, startingAt: start)
        }
        try requireActive()
        return try await ProcessRequests.withDeadline(ProcessRequests.deadline(after: interval, startingAt: start)) { () async throws(AccessibilityError) in
            var seen: Set<Element> = []
            func read(_ element: Element) async throws(AccessibilityError) -> ElementSnapshot<Element> {
                try AccessibilityError.require(seen.count <= budget, .incomplete(.nodes))
                return try await element.snapshot(includingRoot || seen.count > 1 ? climbing : root)
            }
            var cursor = self
            while seen.insert(cursor).inserted, case let sample = try await read(cursor) {
                try client.requireTime(interval, startingAt: start)
                let match = includingRoot || seen.count > 1 ? try await select(sample) : nil
                try requireActive()
                switch match {
                case let value?: return value
                case nil: do throws(AccessibilityError) { cursor = try sample.value(\.parent) } catch where error == .init(.noValue) { return nil }
                }
            }
            return nil
        }
    }

    public func firstMatch<Value: Equatable & Sendable>(
        _ attribute: KeyPath<Names, Attribute<Value>>, equals expected: Value, through relationship: TraversalSequence.Relationship = .children, depth: Int? = nil,
        order: TraversalOrder = .breadthFirst, includingRoot: Bool = false, budget: Int
    ) async throws(AccessibilityError) -> Element? {
        let descriptor = Self.names[keyPath: attribute]
        let descendants = traverse(through: relationship, depth: depth, reportingDepthLimit: false, order: order, includingRoot: includingRoot, budget: budget)
        var failure: AccessibilityError?
        let match = try await descendants.firstReading { event async throws(AccessibilityError) -> Element? in
            do throws(AccessibilityError) {
                switch event {
                case .element(let element, _): return try await element.attribute(descriptor)() == expected ? element : nil
                case .failure(_, let error): throw error
                case .limit(let limit): throw .incomplete(limit)
                }
            } catch where error.isAbsent { return nil } catch where error != .cancelled {
                failure = failure ?? error
                return nil
            }
        }
        return switch (match, failure) {
        case (nil, let failure?): throw failure
        case (let match, _): match
        }
    }
}
