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

    public init(_ items: some Sequence<(id: ID, bounds: CGRect)>) { self.init(OrderedDictionary(items.lazy.map { ($0.id, $0.bounds) }) { _, last in last }) }

    public init(points: some Sequence<(id: ID, point: CGPoint)>) { self.init(points.lazy.map { (id: $0.id, bounds: CGRect(origin: $0.point, size: .zero)) }) }

    public var contentBounds: CGRect? { nodes.first?.bounds }

    private func branches(of index: Int) -> (left: Int, right: Int) { (index + 1, nodes[index + 1].end) }

    // --- [QUERIES]

    package func entry(for id: ID) -> Entry? { leaves[id].map { entries[$0.entry] } }

    public func bounds(for id: ID) -> CGRect? { entry(for: id)?.bounds }

    public func entries(intersecting rect: CGRect, margin: CGFloat = 0) -> [Entry] { candidates(in: rect, margin: margin).sorted { first, second in first.order < second.order } }

    public func entries(containing point: CGPoint, margin: CGFloat = 0) -> [Entry] { entries(intersecting: CGRect(origin: point, size: .zero), margin: margin) }

    public func ids(intersecting rect: CGRect, where admits: (Entry) -> Bool = { _ in true }) -> Set<ID> { Set(reached { $0.intersects(rect) }.compactMap { admits($0) ? $0.id : nil }) }

    public func matches(within radius: CGFloat, of point: CGPoint, where admits: (Entry) -> Bool = { _ in true }) -> [Match] {
        candidates(in: CGRect(origin: point, size: .zero), margin: radius).compactMap { entry -> Match? in
            let distance = entry.bounds.distance(to: point)
            return distance <= radius && admits(entry) ? Match(entry: entry, distance: distance) : nil
        }.sorted(by: Self.precedes)
    }

    public func nearest(to point: CGPoint, within radius: CGFloat = .infinity, where admits: (Entry) -> Bool = { _ in true }) -> Match? {
        func candidate(_ index: Int) -> (index: Int, distance: CGFloat) { (index, nodes[index].bounds.distance(to: point)) }
        func closest(_ best: Match?, below branch: (index: Int, distance: CGFloat)) -> Match? {
            switch nodes[branch.index].entry {
            case _ where !(branch.distance <= min(radius, best?.distance ?? .infinity)): return best
            case let entry?:
                let match = Match(entry: entries[entry], distance: branch.distance)
                return best.map { held in Self.precedes(match, held) } != false && admits(match.entry) ? match : best
            case nil:
                let (left, right) = branches(of: branch.index)
                let (a, b) = (candidate(left), candidate(right))
                let (near, far) = a.distance <= b.distance ? (a, b) : (b, a)
                return closest(closest(best, below: near), below: far)
            }
        }
        return nodes.isEmpty ? nil : closest(nil, below: candidate(0))
    }

    private static func precedes(_ lhs: Match, _ rhs: Match) -> Bool { (lhs.distance, lhs.entry.order) < (rhs.distance, rhs.entry.order) }

    private func candidates(in rect: CGRect, margin: CGFloat) -> some Sequence<Entry> {
        let (left, right) = (rect.minX - margin, rect.maxX + margin)
        let (top, bottom) = (rect.minY - margin, rect.maxY + margin)
        let valid = !rect.isNull && left <= right && top <= bottom
        return reached { bounds in valid && bounds.minX <= right && bounds.maxX >= left && bounds.minY <= bottom && bounds.maxY >= top }
    }

    private func reached(_ reaches: @escaping (CGRect) -> Bool) -> some Sequence<Entry> {
        sequence(state: 0) { [nodes] index -> Int?? in
            nodes[index...].first.map { node in
                let isReached = reaches(node.bounds)
                index = isReached ? index + 1 : node.end
                return isReached ? node.entry : nil
            }
        }.lazy.compacted().map { entries[$0] }
    }

    // --- [UPDATES]

    public mutating func update(_ changes: some Sequence<(id: ID, bounds: CGRect)>) {
        let changes = OrderedDictionary(changes.lazy.map { ($0.id, $0.bounds) }) { _, last in last }.filter { id, bounds in
            leaves[id].map { place in !bounds.isIndexable || entries[place.entry].bounds != bounds.standardized } ?? bounds.isIndexable
        }
        let moves = changes.compactMap { id, bounds in bounds.isIndexable ? leaves[id].map { place in (place: place, bounds: bounds.standardized) } : nil }
        self = moves.count == changes.count ? moving(moves) : Self(OrderedDictionary(uniqueKeysWithValues: entries.lazy.map { ($0.id, $0.bounds) }).merging(changes) { _, changed in changed })
    }

    public mutating func remove(_ ids: some Sequence<ID>) {
        let removed = Set(ids.filter { leaves[$0] != nil })
        self = removed.isEmpty ? self : Self(entries.lazy.filter { !removed.contains($0.id) }.map { (id: $0.id, bounds: $0.bounds) })
    }

    private consuming func moving(_ moves: [(place: (node: Int, entry: Int), bounds: CGRect)]) -> Self {
        moves.forEach { place, bounds in
            nodes[place.node].bounds = bounds
            entries[place.entry] = Entry(id: entries[place.entry].id, bounds: bounds, order: place.entry)
        }
        let ancestors = Set(moves.lazy.flatMap { [nodes] move in sequence(first: move.place.node) { nodes[$0].parent }.dropFirst() })
        ancestors.sorted(by: >).forEach { refit($0) }
        return self
    }

    private mutating func refit(_ index: Int) {
        let (left, right) = branches(of: index)
        nodes[index].bounds = nodes[left].bounds.union(nodes[right].bounds)
    }

    private init(_ items: OrderedDictionary<ID, CGRect>) {
        entries = items.lazy.filter { $0.value.isIndexable }.enumerated().map { order, item in Entry(id: item.key, bounds: item.value.standardized, order: order) }
        (nodes, leaves) = Self.buildTree(entries)
    }

    private static func buildTree(_ entries: [Entry]) -> ([Node], [ID: (node: Int, entry: Int)]) {
        var nodes: [Node] = []
        nodes.reserveCapacity(max(0, entries.count * 2 - 1))
        var leaves = [ID: (node: Int, entry: Int)](minimumCapacity: entries.count)
        var order = Array(entries.indices)
        func build(_ range: Range<Int>, under parent: Int?) -> CGRect {
            let node = nodes.count
            switch range.count {
            case 0: return .null
            case 1:
                let entry = order[range.lowerBound]
                leaves[entries[entry].id] = (node, entry)
                nodes.append(Node(parent: parent, entry: entry, end: node + 1, bounds: entries[entry].bounds))
                return entries[entry].bounds
            default:
                nodes.append(Node(parent: parent, entry: nil, end: node + 2 * range.count - 1, bounds: .null))
                func spread(_ center: KeyPath<CGRect, CGFloat>) -> CGFloat {
                    let centers = order[range].lazy.map { [entries] index in entries[index].bounds[keyPath: center] }
                    return centers.minAndMax().map { ends in ends.max - ends.min } ?? 0
                }
                let axis: KeyPath<CGRect, CGFloat> = spread(\.midX) >= spread(\.midY) ? \.midX : \.midY
                order[range].sort { [entries] lhs, rhs in (entries[lhs].bounds[keyPath: axis], lhs) < (entries[rhs].bounds[keyPath: axis], rhs) }
                let middle = range.lowerBound + range.count / 2
                let left = build(range.lowerBound..<middle, under: node)
                let right = build(middle..<range.upperBound, under: node)
                let bounds = left.union(right)
                nodes[node].bounds = bounds
                return bounds
            }
        }
        _ = build(order.indices, under: nil)
        return (nodes, leaves)
    }
}

extension SpatialIndex: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { lhs.entries == rhs.entries } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect {
    fileprivate var isIndexable: Bool { !isNull && !isInfinite && [minX, minY, maxX, maxY, width, height].allSatisfy(\.isFinite) }

    fileprivate func distance(to point: CGPoint) -> CGFloat { hypot(max(minX - point.x, 0, point.x - maxX), max(minY - point.y, 0, point.y - maxY)) }
}
