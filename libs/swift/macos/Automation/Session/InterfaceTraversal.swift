internal import IdentifiedCollections

// --- [TYPES] ---------------------------------------------------------------------------

extension ApplicationSession {
    enum TraversalScope: Comparable, Sendable {
        case application
        case leaf
        case menu
        case window
    }

    struct InterfaceTraversal<Node: Identifiable & Sendable>: ~Copyable where Node.ID: Sendable {
        struct Visit: Identifiable, Sendable {
            let id: Node.ID
            let parent: Node.ID?
            let scope: TraversalScope
            let depth: Int
        }

        struct Reading: Sendable {
            var node: Node?
            var depth: Int?
            var next: [Visit] = []
            var truncated: [Node.ID] = []
            var isNewSurface = false
        }

        private let maxUnanswered: Int
        private let prefersNewSurfaces: Bool
        private var frontier: [Visit]
        private var unanswered = 0
        private var expanded: [Node.ID: (scope: TraversalScope, depth: Int, asked: ContinuousClock.Instant)] = [:]
        private(set) var remainingBudget: Int
        private(set) var elements: [Node.ID: Node] = [:]
        private(set) var truncated: [Node.ID] = []
        private(set) var newSurfaces: Set<Node.ID> = []

        init(from starts: [(id: Node.ID, scope: TraversalScope, depth: Int)], budget: Int, maxUnanswered: Int, prefersNewSurfaces: Bool) {
            (remainingBudget, self.maxUnanswered, self.prefersNewSurfaces) = (max(0, budget), maxUnanswered, prefersNewSurfaces)
            frontier = starts.map { start in Visit(id: start.id, parent: nil, scope: start.scope, depth: start.depth) }
        }

        var readAt: [Node.ID: ContinuousClock.Instant] { expanded.mapValues(\.asked) }
        var unexpanded: Set<Node.ID> { Set(elements.keys).subtracting(expanded.keys) }

        mutating func next(isStopped: Bool) -> [Visit] {
            let deepest = IdentifiedArray(frontier, uniquingIDsWith: { held, visit in (held.scope, held.depth) >= (visit.scope, visit.depth) ? held : visit })
            let open = deepest.filter { visit in
                expanded[visit.id].map { prior in (prior.scope, prior.depth) < (visit.scope, visit.depth) } ?? (visit.scope != .application || elements[visit.id] == nil)
            }
            let width = !isStopped && unanswered < maxUnanswered ? remainingBudget : 0
            truncated += open.dropFirst(width).map { visit in visit.parent ?? visit.id }
            frontier = Array(open.prefix(width))
            return frontier
        }

        mutating func record(
            _ answers: [(visit: Visit, reading: Reading)], unanswered count: Int, asked: ContinuousClock.Instant, retaining: (Node, Node) -> Bool = { _, _ in false },
            parent: @escaping (Node) -> Node.ID?
        ) {
            remainingBudget -= frontier.count
            unanswered += count
            let accepted: [(visit: Visit, reading: Reading)]
            switch answers.firstIndex(where: { $0.reading.isNewSurface && prefersNewSurfaces && newSurfaces.isEmpty }) {
            case nil: accepted = answers
            case let first?:
                accepted = answers[first...].filter(\.reading.isNewSurface)
                let above = Set(accepted.lazy.compactMap(\.visit.parent).flatMap { [elements] start in Swift.sequence(first: start) { id in elements[id].flatMap(parent) }.prefix(elements.count) })
                (elements, expanded, truncated) = (elements.filter { id, _ in above.contains(id) }, [:], [])
                newSurfaces = Set(accepted.map(\.visit.id))
            }
            let updates = accepted.filter { visit, reading in expanded[visit.id] == nil || elements[visit.id].flatMap { prior in reading.node.map { current in retaining(prior, current) } } != true }
            elements.merge(updates.lazy.compactMap(\.reading.node).map { ($0.id, $0) }) { _, latest in latest }
            expanded.merge(updates.compactMap { visit, reading in reading.depth.map { (visit.id, (visit.scope, $0, asked)) } }) { _, latest in latest }
            truncated += accepted.flatMap(\.reading.truncated)
            frontier = updates.flatMap(\.reading.next)
        }
    }
}
