public import CoreGraphics
private import OrderedCollections

// --- [MODELS] --------------------------------------------------------------------------

public struct SpatialEntry<ID: Hashable & Sendable>: Equatable, Hashable, Sendable {
    public let id: ID
    public let bounds: CGRect
    public let order: Int

    public init(id: ID, bounds: CGRect, order: Int = 0) {
        self.id = id
        self.bounds = bounds
        self.order = order
    }
}

public struct SpatialMatch<ID: Hashable & Sendable>: Equatable, Hashable, Sendable {
    public let id: ID
    public let bounds: CGRect
    public let order: Int
    public let distanceSquared: CGFloat

    public var distance: CGFloat { distanceSquared.squareRoot() }

    public init(id: ID, bounds: CGRect, order: Int, distanceSquared: CGFloat) {
        self.id = id
        self.bounds = bounds
        self.order = order
        self.distanceSquared = distanceSquared
    }
}

public struct SpatialIndex<ID: Hashable & Sendable>: Equatable, Sendable {
    // --- [NODES]

    private enum NodeKind: Equatable, Sendable {
        case leaf(entryIndex: Int)
        case branch(left: Int, right: Int)
    }

    private struct Node: Equatable, Sendable {
        var bounds: CGRect
        let parent: Int
        let kind: NodeKind
    }

    // --- [STORAGE]

    public static var empty: Self { Self() }

    public let entries: [SpatialEntry<ID>]
    private let entryIndexByID: [ID: Int]
    private let leafNodeByEntry: [Int]
    private let nodes: [Node]

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }
    public var contentBounds: CGRect? { nodes.first?.bounds }

    public init() {
        entries = []
        entryIndexByID = [:]
        leafNodeByEntry = []
        nodes = []
    }

    public init(_ items: some Sequence<(id: ID, bounds: CGRect)>) {
        var canonical = OrderedDictionary<ID, CGRect>()
        items.forEach { item in
            Self.sanitizedBounds(item.bounds).map { rect in canonical[item.id] = rect }
        }
        let entries = canonical.enumerated().map { index, pair in SpatialEntry(id: pair.key, bounds: pair.value, order: index) }
        self.init(canonicalEntries: entries)
    }

    public init(points: some Sequence<(id: ID, point: CGPoint)>) {
        self.init(
            points.compactMap { item in
                item.point.x.isFinite && item.point.y.isFinite ? (id: item.id, bounds: CGRect(origin: item.point, size: .zero)) : nil
            })
    }

    private init(canonicalEntries: [SpatialEntry<ID>]) {
        self.entries = canonicalEntries
        self.entryIndexByID = Dictionary(uniqueKeysWithValues: canonicalEntries.enumerated().map { index, entry in (entry.id, index) })
        var nodes: [Node] = []
        nodes.reserveCapacity(canonicalEntries.isEmpty ? 0 : canonicalEntries.count * 2 - 1)
        var leafNodeByEntry = Array(repeating: -1, count: canonicalEntries.count)
        var order = Array(canonicalEntries.indices)
        switch order.isEmpty ? nil as Range<Int>? : order.startIndex..<order.endIndex {
        case let range?: _ = Self.buildNode(entries: canonicalEntries, order: &order, range: range, parent: -1, nodes: &nodes, leafNodeByEntry: &leafNodeByEntry)
        case nil: break
        }
        self.leafNodeByEntry = leafNodeByEntry
        self.nodes = nodes
    }

    private init(entries: [SpatialEntry<ID>], entryIndexByID: [ID: Int], leafNodeByEntry: [Int], nodes: [Node]) {
        self.entries = entries
        self.entryIndexByID = entryIndexByID
        self.leafNodeByEntry = leafNodeByEntry
        self.nodes = nodes
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.entries == rhs.entries }

    // --- [QUERIES]

    public func bounds(for id: ID) -> CGRect? { entryIndexByID[id].map { index in entries[index].bounds } }

    public func intersecting(_ rect: CGRect, margin: CGFloat = 0) -> [ID] { entriesIntersecting(rect, margin: margin).map(\.id) }

    public func entriesIntersecting(_ rect: CGRect, margin: CGFloat = 0) -> [SpatialEntry<ID>] {
        switch (Self.expandedBounds(rect, margin: margin), nodes.isEmpty ? nil as Int? : 0) {
        case (let query?, let root?):
            var matches: [SpatialEntry<ID>] = []
            collectIntersecting(nodeIndex: root, query: query, matches: &matches)
            return matches.sorted { lhs, rhs in lhs.order < rhs.order }
        default: return []
        }
    }

    public func containing(_ point: CGPoint, margin: CGFloat = 0) -> [ID] { entriesContaining(point, margin: margin).map(\.id) }

    public func entriesContaining(_ point: CGPoint, margin: CGFloat = 0) -> [SpatialEntry<ID>] {
        point.x.isFinite && point.y.isFinite ? entriesIntersecting(CGRect(origin: point, size: .zero), margin: margin) : []
    }

    public func within(radius: CGFloat, of point: CGPoint, excluding: Set<ID> = [], where predicate: (SpatialEntry<ID>) -> Bool = { _ in true }) -> [SpatialMatch<ID>] {
        let validRadius = radius.isFinite ? (radius >= 0 ? radius : nil) : (radius == .infinity ? radius : nil)
        return switch (point.x.isFinite && point.y.isFinite ? validRadius : nil, nodes.isEmpty ? nil as Int? : 0) {
        case (let maxRadius?, let root?):
            {
                let limitSquared = maxRadius.isInfinite ? CGFloat.infinity : maxRadius * maxRadius
                var matches: [SpatialMatch<ID>] = []
                collectWithin(nodeIndex: root, point: point, limitSquared: limitSquared, excluding: excluding, predicate: predicate, matches: &matches)
                return matches.sorted(by: Self.matchPrecedes)
            }()
        default: []
        }
    }

    public func nearest(to point: CGPoint, within radius: CGFloat = .infinity, excluding: Set<ID> = [], where predicate: (SpatialEntry<ID>) -> Bool = { _ in true }) -> SpatialMatch<ID>? {
        let validRadius = radius.isFinite ? (radius >= 0 ? radius : nil) : (radius == .infinity ? radius : nil)
        return switch (point.x.isFinite && point.y.isFinite ? validRadius : nil, nodes.isEmpty ? nil as Int? : 0) {
        case (let maxRadius?, let root?):
            {
                var bestLimit = maxRadius.isInfinite ? CGFloat.infinity : maxRadius * maxRadius
                var best: SpatialMatch<ID>?
                searchNearest(nodeIndex: root, point: point, excluding: excluding, predicate: predicate, bestLimit: &bestLimit, best: &best)
                return best
            }()
        default: nil
        }
    }

    // --- [UPDATES]

    public func updating(id: ID, bounds: CGRect) -> Self {
        switch Self.sanitizedBounds(bounds) {
        case nil: removing(id)
        case let rect?:
            switch entryIndexByID[id] {
            case let existingIndex?:
                let current = entries[existingIndex]
                return current.bounds == rect
                    ? self
                    : {
                        var updatedEntries = entries
                        updatedEntries[existingIndex] = SpatialEntry(id: id, bounds: rect, order: current.order)
                        var updatedNodes = nodes
                        let leafIndex = leafNodeByEntry[existingIndex]
                        updatedNodes[leafIndex].bounds = rect
                        let firstAncestor = nodes[leafIndex].parent
                        sequence(first: firstAncestor >= 0 ? firstAncestor : nil) { ancestor in
                            let parent = nodes[ancestor].parent
                            return parent >= 0 ? parent : nil
                        }.forEach { ancestor in
                            switch updatedNodes[ancestor].kind {
                            case .branch(let left, let right): updatedNodes[ancestor].bounds = Self.unionBounds(updatedNodes[left].bounds, updatedNodes[right].bounds)
                            case .leaf: break
                            }
                        }
                        return Self(entries: updatedEntries, entryIndexByID: entryIndexByID, leafNodeByEntry: leafNodeByEntry, nodes: updatedNodes)
                    }()
            case nil:
                let appended = entries + [SpatialEntry(id: id, bounds: rect, order: entries.count)]
                return Self(canonicalEntries: appended)
            }
        }
    }

    public func removing(_ id: ID) -> Self {
        switch entryIndexByID[id] {
        case nil: self
        case .some:
            let remaining = entries.filter { entry in entry.id != id }.enumerated().map { index, entry in SpatialEntry(id: entry.id, bounds: entry.bounds, order: index) }
            return Self(canonicalEntries: remaining)
        }
    }

    public func removing(_ ids: some Sequence<ID>) -> Self {
        let excluded = Set(ids)
        return excluded.isEmpty
            ? self
            : {
                let remaining = entries.filter { entry in !excluded.contains(entry.id) }
                return remaining.count == entries.count
                    ? self : Self(canonicalEntries: remaining.enumerated().map { index, entry in SpatialEntry(id: entry.id, bounds: entry.bounds, order: index) })
            }()
    }

    // --- [TRAVERSAL]

    private func collectIntersecting(nodeIndex: Int, query: CGRect, matches: inout [SpatialEntry<ID>]) {
        let node = nodes[nodeIndex]
        switch Self.overlaps(node.bounds, query) ? node.kind : nil {
        case .leaf(let entryIndex)?: matches.append(entries[entryIndex])
        case .branch(let left, let right)?:
            collectIntersecting(nodeIndex: left, query: query, matches: &matches)
            collectIntersecting(nodeIndex: right, query: query, matches: &matches)
        case nil: break
        }
    }

    private func collectWithin(
        nodeIndex: Int, point: CGPoint, limitSquared: CGFloat, excluding: Set<ID>, predicate: (SpatialEntry<ID>) -> Bool, matches: inout [SpatialMatch<ID>]
    ) {
        let node = nodes[nodeIndex]
        let lowerBound = Self.distanceSquared(from: point, to: node.bounds)
        switch lowerBound <= limitSquared ? node.kind : nil {
        case .leaf(let entryIndex)?:
            let entry = entries[entryIndex]
            switch !excluding.contains(entry.id) && predicate(entry) ? entry : nil {
            case let matched?: matches.append(SpatialMatch(id: matched.id, bounds: matched.bounds, order: matched.order, distanceSquared: lowerBound))
            case nil: break
            }
        case .branch(let left, let right)?:
            collectWithin(nodeIndex: left, point: point, limitSquared: limitSquared, excluding: excluding, predicate: predicate, matches: &matches)
            collectWithin(nodeIndex: right, point: point, limitSquared: limitSquared, excluding: excluding, predicate: predicate, matches: &matches)
        case nil: break
        }
    }

    private func searchNearest(
        nodeIndex: Int, point: CGPoint, excluding: Set<ID>, predicate: (SpatialEntry<ID>) -> Bool, bestLimit: inout CGFloat, best: inout SpatialMatch<ID>?
    ) {
        let node = nodes[nodeIndex]
        let lowerBound = Self.distanceSquared(from: point, to: node.bounds)
        switch lowerBound <= bestLimit ? node.kind : nil {
        case .leaf(let entryIndex)?:
            let entry = entries[entryIndex]
            let candidate = !excluding.contains(entry.id) && predicate(entry) ? SpatialMatch(id: entry.id, bounds: entry.bounds, order: entry.order, distanceSquared: lowerBound) : nil
            switch (candidate, best) {
            case (let found?, nil):
                best = found
                bestLimit = found.distanceSquared
            case (let found?, let current?) where Self.matchPrecedes(found, current):
                best = found
                bestLimit = found.distanceSquared
            default: break
            }
        case .branch(let left, let right)?:
            let leftDistance = Self.distanceSquared(from: point, to: nodes[left].bounds)
            let rightDistance = Self.distanceSquared(from: point, to: nodes[right].bounds)
            let (first, second) = leftDistance <= rightDistance ? (left, right) : (right, left)
            searchNearest(nodeIndex: first, point: point, excluding: excluding, predicate: predicate, bestLimit: &bestLimit, best: &best)
            searchNearest(nodeIndex: second, point: point, excluding: excluding, predicate: predicate, bestLimit: &bestLimit, best: &best)
        case nil: break
        }
    }

    // --- [CONSTRUCTION]

    private static func buildNode(
        entries: [SpatialEntry<ID>], order: inout [Int], range: Range<Int>, parent: Int, nodes: inout [Node], leafNodeByEntry: inout [Int]
    ) -> Int {
        switch range.count {
        case 1:
            let entryIndex = order[range.lowerBound]
            let nodeIndex = nodes.count
            nodes.append(Node(bounds: entries[entryIndex].bounds, parent: parent, kind: .leaf(entryIndex: entryIndex)))
            leafNodeByEntry[entryIndex] = nodeIndex
            return nodeIndex
        default:
            let centroids = range.reduce((minX: CGFloat.infinity, maxX: -CGFloat.infinity, minY: CGFloat.infinity, maxY: -CGFloat.infinity)) { span, position in
                let rect = entries[order[position]].bounds
                let cx = rect.midX
                let cy = rect.midY
                return (min(span.minX, cx), max(span.maxX, cx), min(span.minY, cy), max(span.maxY, cy))
            }
            let splitAlongX = (centroids.maxX - centroids.minX) >= (centroids.maxY - centroids.minY)
            order[range].sort { lhs, rhs in
                let leftBounds = entries[lhs].bounds
                let rightBounds = entries[rhs].bounds
                let leftKey = splitAlongX ? leftBounds.midX : leftBounds.midY
                let rightKey = splitAlongX ? rightBounds.midX : rightBounds.midY
                return leftKey == rightKey ? entries[lhs].order < entries[rhs].order : leftKey < rightKey
            }
            let middle = range.lowerBound + range.count / 2
            let nodeIndex = nodes.count
            nodes.append(Node(bounds: .zero, parent: parent, kind: .branch(left: -1, right: -1)))
            let left = buildNode(entries: entries, order: &order, range: range.lowerBound..<middle, parent: nodeIndex, nodes: &nodes, leafNodeByEntry: &leafNodeByEntry)
            let right = buildNode(entries: entries, order: &order, range: middle..<range.upperBound, parent: nodeIndex, nodes: &nodes, leafNodeByEntry: &leafNodeByEntry)
            nodes[nodeIndex] = Node(bounds: unionBounds(nodes[left].bounds, nodes[right].bounds), parent: parent, kind: .branch(left: left, right: right))
            return nodeIndex
        }
    }

    // --- [GEOMETRY]

    private static func sanitizedBounds(_ rect: CGRect) -> CGRect? {
        let valid = !rect.isNull && rect.origin.x.isFinite && rect.origin.y.isFinite && rect.size.width.isFinite && rect.size.height.isFinite
        return valid ? rect.standardized : nil
    }

    private static func expandedBounds(_ rect: CGRect, margin: CGFloat) -> CGRect? {
        let padding = margin.isFinite ? max(0, margin) : nil
        return switch (sanitizedBounds(rect), padding) {
        case (let base?, let pad?): CGRect(x: base.minX - pad, y: base.minY - pad, width: base.width + pad * 2, height: base.height + pad * 2)
        default: nil
        }
    }

    private static func unionBounds(_ lhs: CGRect, _ rhs: CGRect) -> CGRect {
        let minX = min(lhs.minX, rhs.minX)
        let minY = min(lhs.minY, rhs.minY)
        let maxX = max(lhs.maxX, rhs.maxX)
        let maxY = max(lhs.maxY, rhs.maxY)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func overlaps(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        lhs.minX <= rhs.maxX && lhs.maxX >= rhs.minX && lhs.minY <= rhs.maxY && lhs.maxY >= rhs.minY
    }

    private static func distanceSquared(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, max(0, point.x - rect.maxX))
        let dy = max(rect.minY - point.y, max(0, point.y - rect.maxY))
        return dx * dx + dy * dy
    }

    private static func matchPrecedes(_ lhs: SpatialMatch<ID>, _ rhs: SpatialMatch<ID>) -> Bool {
        lhs.distanceSquared == rhs.distanceSquared ? lhs.order < rhs.order : lhs.distanceSquared < rhs.distanceSquared
    }
}
