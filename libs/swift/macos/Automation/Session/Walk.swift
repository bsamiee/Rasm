internal import IdentifiedCollections

// --- [TYPES] ---------------------------------------------------------------------------

extension ApplicationSession {
    enum Reach: Comparable, Sendable {
        case application
        case leaf
        case menu
        case window
    }

    struct Walk<Node: Identifiable & Sendable>: ~Copyable where Node.ID: Sendable {
        struct Visit: Identifiable, Sendable {
            let id: Node.ID
            let parent: Node.ID?
            let reach: Reach
            let depth: Int
        }

        struct Reading: Sendable {
            var node: Node?
            var depth: Int?
            var next: [Visit] = []
            var truncated: [Node.ID] = []
            var isNewSurface = false
        }

        private let patience: Int
        private let prefersNewSurfaces: Bool
        private var frontier: [Visit]
        private var unanswered = 0
        private var expanded: [Node.ID: (reach: Reach, depth: Int, asked: ContinuousClock.Instant)] = [:]
        private(set) var room: Int
        private(set) var elements: [Node.ID: Node] = [:]
        private(set) var truncated: [Node.ID] = []
        private(set) var prioritized: Set<Node.ID> = []

        init(from starts: [(id: Node.ID, reach: Reach, depth: Int)], budget: Int, patience: Int, prefersNewSurfaces: Bool) {
            (room, self.patience, self.prefersNewSurfaces) = (max(0, budget), patience, prefersNewSurfaces)
            frontier = starts.map { start in Visit(id: start.id, parent: nil, reach: start.reach, depth: start.depth) }
        }

        var stamped: [Node.ID: ContinuousClock.Instant] { expanded.mapValues(\.asked) }
        var headers: Set<Node.ID> { Set(elements.keys).subtracting(expanded.keys) }

        mutating func next(isStopped: Bool) -> [Visit] {
            let deepest = IdentifiedArray(frontier, uniquingIDsWith: { held, visit in (held.reach, held.depth) >= (visit.reach, visit.depth) ? held : visit })
            let open = deepest.filter { visit in
                switch expanded[visit.id] {
                case let prior?: (prior.reach, prior.depth) < (visit.reach, visit.depth)
                case nil: visit.reach != .application || elements[visit.id] == nil
                }
            }
            let width = !isStopped && unanswered < patience ? room : 0
            truncated += open.dropFirst(width).map { visit in visit.parent ?? visit.id }
            frontier = Array(open.prefix(width))
            return frontier
        }

        mutating func record(
            _ answers: [(visit: Visit, reading: Reading)], unanswered count: Int, asked: ContinuousClock.Instant, retaining: (Node, Node) -> Bool = { _, _ in false },
            parent: @escaping (Node) -> Node.ID?
        ) {
            room -= frontier.count
            unanswered += count
            let accepted: [(visit: Visit, reading: Reading)]
            switch answers.firstIndex(where: { $0.reading.isNewSurface && prefersNewSurfaces && prioritized.isEmpty }) {
            case nil: accepted = answers
            case let first?:
                accepted = answers[first...].filter(\.reading.isNewSurface)
                let above = Set(accepted.lazy.compactMap(\.visit.parent).flatMap { [elements] start in Swift.sequence(first: start) { id in elements[id].flatMap(parent) }.prefix(elements.count) })
                (elements, expanded, truncated) = (elements.filter { id, _ in above.contains(id) }, [:], [])
                prioritized = Set(accepted.map(\.visit.id))
            }
            let updates = accepted.filter { visit, reading in
                switch (expanded[visit.id], elements[visit.id], reading.node) {
                case (.some, let prior?, let current?): !retaining(prior, current)
                default: true
                }
            }
            elements.merge(updates.lazy.compactMap(\.reading.node).map { ($0.id, $0) }) { _, latest in latest }
            expanded.merge(updates.compactMap { visit, reading in reading.depth.map { (visit.id, (visit.reach, $0, asked)) } }) { _, latest in latest }
            truncated += accepted.flatMap(\.reading.truncated)
            frontier = updates.flatMap(\.reading.next)
        }
    }
}
