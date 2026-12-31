internal import Algorithms
public import CoreGraphics
internal import MemberwiseInit
private import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct SpatialIndex<ID: Hashable & Sendable>: Sendable {
    @MemberwiseInit(.public) public struct Entry: Hashable, Identifiable, Sendable {
        public let id: ID
        public let bounds: CGRect
        @Init(default: 0) public let order: Int
    }

    public struct Match: Hashable, Sendable {
        public let entry: Entry
        public let distance: CGFloat
    }

    private struct Node: Sendable {
        let parent: Int?
        let entry: Int?
        let end: Int
        var bounds: CGRect
    }

    public private(set) var entries: [Entry] = []
    private var leaves: [ID: (node: Int, entry: Int)] = [:]
    private var nodes: [Node] = []

    public init() {}

    public init(_ items: some Sequence<(id: ID, bounds: CGRect)>) { rebuild(OrderedDictionary(items.lazy.map { ($0.id, $0.bounds) }) { _, last in last }) }

    public init(points: some Sequence<(id: ID, point: CGPoint)>) { self.init(points.lazy.map { (id: $0.id, bounds: CGRect(origin: $0.point, size: .zero)) }) }

    public var contentBounds: CGRect? { nodes.first?.bounds }

    public func bounds(for id: ID) -> CGRect? { leaves[id].map { entries[$0.entry].bounds } }

    // --- [QUERIES]

    public func entries(intersecting rect: CGRect, margin: CGFloat = 0) -> [Entry] {
        let query = rect.standardized.insetBy(dx: -margin, dy: -margin)
        return reached { bounds in bounds.minX <= query.maxX && bounds.maxX >= query.minX && bounds.minY <= query.maxY && bounds.maxY >= query.minY }.sorted { first, second in
            first.order < second.order
        }
    }

    public func entries(containing point: CGPoint, margin: CGFloat = 0) -> [Entry] { entries(intersecting: CGRect(origin: point, size: .zero), margin: margin) }

    public func ids(intersecting rect: CGRect, where admits: (Entry) -> Bool = { _ in true }) -> Set<ID> {
        Set(entries(intersecting: rect).compactMap { entry in entry.bounds.intersects(rect) && admits(entry) ? entry.id : nil })
    }

    public func matches(within radius: CGFloat, of point: CGPoint, where admits: (Entry) -> Bool = { _ in true }) -> [Match] {
        reached { bounds in bounds.distance(to: point) <= radius }.filter(admits).map { Match(entry: $0, distance: $0.bounds.distance(to: point)) }.sorted(by: Self.precedes)
    }

    public func nearest(to point: CGPoint, within radius: CGFloat = .infinity, where admits: (Entry) -> Bool = { _ in true }) -> Match? {
        func closest(_ best: Match?, below index: Int) -> Match? {
            let node = nodes[index]
            let distance = node.bounds.distance(to: point)
            switch (distance <= min(radius, best?.distance ?? .infinity), node.entry) {
            case (false, _): return best
            case (true, let entry?):
                let match = Match(entry: entries[entry], distance: distance)
                return best.map { held in Self.precedes(match, held) } != false && admits(match.entry) ? match : best
            case (true, nil):
                let (left, right) = branches(of: index)
                let (near, far) = nodes[left].bounds.distance(to: point) <= nodes[right].bounds.distance(to: point) ? (left, right) : (right, left)
                return closest(closest(best, below: near), below: far)
            }
        }
        return nodes.isEmpty ? nil : closest(nil, below: 0)
    }

    private static func precedes(_ lhs: Match, _ rhs: Match) -> Bool { (lhs.distance, lhs.entry.order) < (rhs.distance, rhs.entry.order) }

    private func reached(_ reaches: @escaping (CGRect) -> Bool) -> [Entry] {
        sequence(state: 0) { [nodes] index -> Int?? in
            nodes[index...].first.map { node in
                let isReached = reaches(node.bounds)
                index = isReached ? index + 1 : node.end
                return isReached ? node.entry : nil
            }
        }.compactMap { entry in entry.map { entries[$0] } }
    }

    private func branches(of index: Int) -> (left: Int, right: Int) { (index + 1, nodes[index + 1].end) }

    // --- [UPDATES]

    public mutating func update(_ changes: some Sequence<(id: ID, bounds: CGRect)>) {
        let changes = OrderedDictionary(changes.lazy.map { ($0.id, $0.bounds) }) { _, last in last }.filter { id, bounds in
            leaves[id].map { place in !bounds.isIndexable || entries[place.entry].bounds != bounds.standardized } ?? bounds.isIndexable
        }
        let moves = changes.compactMap { id, bounds in bounds.isIndexable ? leaves[id].map { place in (place: place, bounds: bounds.standardized) } : nil }
        moves.count == changes.count ? move(moves) : rebuild(OrderedDictionary(uniqueKeysWithValues: entries.lazy.map { ($0.id, $0.bounds) }).merging(changes) { _, changed in changed })
    }

    public mutating func remove(_ ids: some Sequence<ID>) {
        let removed = Set(ids.filter { leaves[$0] != nil })
        self = removed.isEmpty ? self : Self(entries.lazy.filter { !removed.contains($0.id) }.map { (id: $0.id, bounds: $0.bounds) })
    }

    private mutating func move(_ moves: [(place: (node: Int, entry: Int), bounds: CGRect)]) {
        moves.forEach { place, bounds in
            nodes[place.node].bounds = bounds
            entries[place.entry] = Entry(id: entries[place.entry].id, bounds: bounds, order: place.entry)
        }
        let ancestors = Set(moves.lazy.flatMap { [nodes] move in sequence(first: move.place.node) { nodes[$0].parent }.dropFirst() })
        ancestors.sorted(by: >).forEach { refit($0) }
    }

    private mutating func refit(_ index: Int) {
        let (left, right) = branches(of: index)
        nodes[index].bounds = nodes[left].bounds.union(nodes[right].bounds)
    }

    private mutating func rebuild(_ items: OrderedDictionary<ID, CGRect>) {
        entries = items.lazy.filter { $0.value.isIndexable }.enumerated().map { order, item in Entry(id: item.key, bounds: item.value.standardized, order: order) }
        nodes = []
        nodes.reserveCapacity(max(0, entries.count * 2 - 1))
        var order = Array(entries.indices)
        [order.indices].filter { range in !range.isEmpty }.forEach { range in build(range, of: &order, under: nil) }
        leaves = Dictionary(uniqueKeysWithValues: nodes.enumerated().lazy.compactMap { [entries] index, node in node.entry.map { entry in (entries[entry].id, (node: index, entry: entry)) } })
    }

    private mutating func build(_ range: Range<Int>, of order: inout [Int], under parent: Int?) {
        let node = nodes.count
        let entry = range.count == 1 ? order[range.lowerBound] : nil
        nodes.append(Node(parent: parent, entry: entry, end: node + 2 * range.count - 1, bounds: entry.map { entries[$0].bounds } ?? .null))
        switch entry {
        case .some: return
        case nil:
            func spread(_ center: KeyPath<CGRect, CGFloat>) -> CGFloat {
                let centers = order[range].lazy.map { [entries] index in entries[index].bounds[keyPath: center] }
                return centers.minAndMax().map { ends in ends.max - ends.min } ?? 0
            }
            let axis: KeyPath<CGRect, CGFloat> = spread(\.midX) >= spread(\.midY) ? \.midX : \.midY
            order[range].sort { [entries] lhs, rhs in (entries[lhs].bounds[keyPath: axis], lhs) < (entries[rhs].bounds[keyPath: axis], rhs) }
            let middle = range.lowerBound + range.count / 2
            build(range.lowerBound..<middle, of: &order, under: node)
            build(middle..<range.upperBound, of: &order, under: node)
            refit(node)
        }
    }
}

extension SpatialIndex: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { lhs.entries == rhs.entries } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect {
    fileprivate var isIndexable: Bool { !isNull && !isInfinite && [minX, minY, maxX, maxY, width, height].allSatisfy(\.isFinite) }

    fileprivate func distance(to point: CGPoint) -> CGFloat { hypot(max(minX - point.x, 0, point.x - maxX), max(minY - point.y, 0, point.y - maxY)) }
}
