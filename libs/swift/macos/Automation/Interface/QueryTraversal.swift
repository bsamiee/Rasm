internal import Algorithms
internal import DequeModule
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

extension InterfaceQuery {
    struct Traversal<Node: Hashable & Sendable, Match: Sendable>: Sendable {
        struct Visit: Sendable {
            let node: Node
            let depth: Int
            let isCandidate: Bool
            var childLimit: Int?
        }

        struct Reading: Sendable {
            var children: [Node] = []
            var isTruncated = false
            var match: Match?
            var isComplete = true
        }

        private let levels: Int?
        private let countsBelow: Bool
        private let order: Order
        private let offset: Int
        private let end: Int
        private let budget: Int
        private var pending: Deque<Visit> = []
        private var reached: [Node: Int] = [:]
        private var found: [Match] = []
        private var cuts: OrderedSet<Results.Limit>
        private(set) var visited = 0

        init(from starts: [Node], levels: Int?, countingBelow countsBelow: Bool = true, order: Order = .breadthFirst, offset: Int, limit: Int, budget: Int, cuts: OrderedSet<Results.Limit> = []) {
            let end = offset.addingReportingOverflow(limit)
            (self.levels, self.countsBelow, self.order, self.offset, self.end, self.budget, self.cuts) = (levels, countsBelow, order, offset, end.overflow ? .max : end.partialValue, budget, cuts)
            insert(starts, at: 0)
            trim()
        }

        // --- [PROGRESS]

        func completed<Failure: Error>(by read: ([Visit]) async throws(Failure) -> [Reading?]) async throws(Failure) -> Self {
            var walk = self
            while let (visits, readings) = try await Self.answered(walk.next(), by: read) { walk.record(Array(zip(visits, readings))) }
            return walk
        }

        private static func answered<Failure: Error>(_ visits: [Visit], by read: ([Visit]) async throws(Failure) -> [Reading?]) async throws(Failure) -> (visits: [Visit], readings: [Reading?])? {
            visits.isEmpty || Task.isCancelled ? nil : (visits, try await read(visits))
        }

        mutating func next() -> [Visit] {
            let room = budget - visited
            let available = found.count < end ? min(pending.count, room) : 0
            let width =
                switch order {
                case .breadthFirst: max(8, 2 * min(available, end - found.count))
                case .depthFirst: 1
                }
            let wave = Array(pending.prefix(min(available, width)))
            pending.removeFirst(wave.count)
            let queued = order == .breadthFirst ? pending.count : 0
            return wave.enumerated().map { position, visit in
                var bounded = visit
                bounded.childLimit =
                    switch levels.map({ levels in levels - visit.depth }) {
                    case let below? where below > 0: max(0, room - position - 1 - queued)
                    case 0? where countsBelow: 0
                    case .some, nil: nil
                    }
                return bounded
            }
        }

        mutating func record(_ answers: [(visit: Visit, reading: Reading?)]) {
            let read = answers.compactMap { visit, reading in reading.map { reading in (visit: visit, reading: reading) } }
            visited += read.count
            found += read.compactMap(\.reading.match)
            cuts.formUnion(read.count == answers.count && read.allSatisfy(\.reading.isComplete) ? [] : [.unavailable])
            cuts.formUnion(read.filter(\.reading.isTruncated).map { entry in entry.visit.depth == levels ? .depth : .nodes })
            read.forEach { visit, reading in insert(reading.children, at: visit.depth + 1) }
            trim()
        }

        private mutating func insert(_ nodes: [Node], at depth: Int) {
            let below = max(0, (levels ?? 0) - depth)
            let fresh = nodes.uniqued().filter { node in reached[node].map { held in held < below } ?? true }
            let visits = fresh.map { node in Visit(node: node, depth: depth, isCandidate: reached[node] == nil && (depth > 0 || levels == nil)) }
            reached.merge(fresh.map { node in (node, below) }) { _, latest in latest }
            switch order {
            case .breadthFirst: pending.append(contentsOf: visits)
            case .depthFirst: pending.prepend(contentsOf: visits)
            }
        }

        private mutating func trim() {
            let excess = max(0, pending.count - (budget - visited))
            pending.removeLast(excess)
            cuts.formUnion(excess > 0 ? [.nodes] : [])
        }

        // --- [RESULTS]

        var matches: ArraySlice<Match> { found.prefix(end).dropFirst(offset) }

        var limits: [Results.Limit] { Array(cuts.union(found.count > end || (found.count == end && !pending.isEmpty) ? [.results] : [])) }
    }
}
