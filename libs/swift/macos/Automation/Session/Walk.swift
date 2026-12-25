internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

extension ApplicationSession {
    enum Reach: Comparable, Sendable {
        case application
        case leaf
        case menu
        case window
    }

    struct Walk<Node: Identifiable & Sendable>: ~Copyable where Node.ID: Sendable {
        struct Visit: Sendable {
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

        private let budget: Int
        private let patience: Int
        private var prefersNewSurfaces: Bool
        private var frontier: [Visit]
        private var unanswered = 0
        private var expanded: [Node.ID: Int] = [:]
        private(set) var elements: [Node.ID: Node] = [:]
        private(set) var stamped: [Node.ID: ContinuousClock.Instant] = [:]
        private(set) var truncated: [Node.ID] = []
        private(set) var prioritized: Set<Node.ID> = []

        init(from starts: [(id: Node.ID, reach: Reach, depth: Int)], budget: Int, patience: Int, prefersNewSurfaces: Bool) {
            (self.budget, self.patience, self.prefersNewSurfaces) = (budget, patience, prefersNewSurfaces)
            frontier = starts.map { start in Visit(id: start.id, parent: nil, reach: start.reach, depth: start.depth) }
        }

        var room: Int { max(0, budget - elements.count) }

        var headers: Set<Node.ID> { Set(elements.keys.filter { id in expanded[id] == nil }) }

        mutating func next(isStopped: Bool) -> [Visit] {
            let deepest = OrderedDictionary(frontier.map { visit in (visit.id, visit) }) { held, visit in (held.reach, held.depth) >= (visit.reach, visit.depth) ? held : visit }
            let open = deepest.values.filter { visit in elements[visit.id] == nil || (visit.reach != .application && (expanded[visit.id].map { depth in depth < visit.depth } ?? true)) }
            let width = isStopped || unanswered >= patience ? 0 : room
            truncated += open.dropFirst(width).map { visit in visit.parent ?? visit.id }
            frontier = []
            return Array(open.prefix(width))
        }

        mutating func record(_ answers: [(visit: Visit, reading: Reading)], unanswered count: Int, asked: ContinuousClock.Instant, parent: @escaping (Node) -> Node.ID?) {
            let surfaces = prefersNewSurfaces ? answers.filter(\.reading.isNewSurface) : []
            unanswered += count
            switch surfaces.isEmpty {
            case true: answers.forEach { answer in absorb(answer.reading, asked: asked) }
            case false:
                restart(at: surfaces.map(\.visit), parent: parent)
                surfaces.forEach { surface in absorb(surface.reading, asked: asked) }
            }
        }

        private mutating func absorb(_ reading: Reading, asked: ContinuousClock.Instant) {
            switch (reading.node, reading.depth) {
            case (let node?, let depth?): (elements[node.id], expanded[node.id], stamped[node.id]) = (node, max(expanded[node.id] ?? depth, depth), asked)
            case (let node?, nil): elements[node.id] = node
            case (nil, _): ()
            }
            truncated += reading.truncated
            frontier += reading.next
        }

        private mutating func restart(at surfaces: [Visit], parent: @escaping (Node) -> Node.ID?) {
            let read = elements
            let above: Set<Node.ID> = surfaces.compactMap(\.parent).reduce(into: []) { above, start in
                above.formUnion(Swift.sequence(first: start) { (id: Node.ID) -> Node.ID? in read[id].flatMap(parent) }.prefix(read.count + 1))
            }
            (elements, expanded, stamped, truncated) = (read.filter { id, _ in above.contains(id) }, [:], [:], [])
            (prioritized, prefersNewSurfaces) = (Set(surfaces.map(\.id)), false)
        }
    }
}
