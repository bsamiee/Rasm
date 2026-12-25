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
        enum Kind: Sendable {
            case leaf(entry: Int)
            case branch(left: Int, right: Int)
        }

        let parent: Int?
        var bounds: CGRect
        var kind: Kind
    }

    public private(set) var entries: [Entry] = []
    private var leaves: [ID: Int] = [:]
    private var nodes: [Node] = []

    public init() {}

    public init(_ items: some Sequence<(id: ID, bounds: CGRect)>) { rebuild(OrderedDictionary(items.lazy.filter { $0.bounds.isIndexable }.map { ($0.id, $0.bounds) }) { _, last in last }) }

    public init(points: some Sequence<(id: ID, point: CGPoint)>) { self.init(points.lazy.map { (id: $0.id, bounds: CGRect(origin: $0.point, size: .zero)) }) }

    public var contentBounds: CGRect? { nodes.first?.bounds }

    public func bounds(for id: ID) -> CGRect? { leaves[id].map { nodes[$0].bounds } }

    // --- [QUERIES]

    public func entries(intersecting rect: CGRect, margin: CGFloat = 0) -> [Entry] {
        let query = rect.standardized.insetBy(dx: -margin, dy: -margin)
        return found { bounds in bounds.minX <= query.maxX && bounds.maxX >= query.minX && bounds.minY <= query.maxY && bounds.maxY >= query.minY }.sorted { first, second in first.order < second.order
        }
    }

    public func entries(containing point: CGPoint, margin: CGFloat = 0) -> [Entry] { entries(intersecting: CGRect(origin: point, size: .zero), margin: margin) }

    public func matches(within radius: CGFloat, of point: CGPoint, where admits: (Entry) -> Bool = { _ in true }) -> [Match] {
        found { bounds in bounds.distance(to: point) <= radius }.filter(admits).map { Match(entry: $0, distance: $0.bounds.distance(to: point)) }.sorted(by: Self.precedes)
    }

    public func nearest(to point: CGPoint, within radius: CGFloat = .infinity, where admits: (Entry) -> Bool = { _ in true }) -> Match? {
        var best: Match?
        visit(nearestTo: point) { bounds in
            bounds.distance(to: point) <= min(radius, best?.distance ?? .infinity)
        } take: { entry in
            let match = Match(entry: entry, distance: entry.bounds.distance(to: point))
            best = admits(entry) && best.map { held in Self.precedes(match, held) } ?? true ? match : best
        }
        return best
    }

    private static func precedes(_ lhs: Match, _ rhs: Match) -> Bool { (lhs.distance, lhs.entry.order) < (rhs.distance, rhs.entry.order) }

    private func found(_ reaches: (CGRect) -> Bool) -> [Entry] {
        var found: [Entry] = []
        visit(reaching: reaches) { found.append($0) }
        return found
    }

    private func visit(_ index: Int = 0, nearestTo point: CGPoint? = nil, reaching reaches: (CGRect) -> Bool, take: (Entry) -> Void) {
        switch nodes[index...].first.flatMap({ reaches($0.bounds) ? $0.kind : nil }) {
        case nil: ()
        case .leaf(let entry): take(entries[entry])
        case .branch(let left, let right):
            let leftFirst = point.map { nodes[left].bounds.distance(to: $0) <= nodes[right].bounds.distance(to: $0) } ?? true
            let (near, far) = leftFirst ? (left, right) : (right, left)
            visit(near, nearestTo: point, reaching: reaches, take: take)
            visit(far, nearestTo: point, reaching: reaches, take: take)
        }
    }

    // --- [UPDATES]

    public mutating func update(_ changes: some Sequence<(id: ID, bounds: CGRect)>) {
        let changes = OrderedDictionary(changes.lazy.map { ($0.id, $0.bounds) }) { _, last in last }.filter { id, bounds in bounds.isIndexable || leaves[id] != nil }
        let moved = changes.compactMap { id, bounds in bounds.isIndexable ? leaves[id].map { ($0, bounds.standardized) } : nil }
        switch moved.count {
        case changes.count:
            moved.forEach { leaf, bounds in
                nodes[leaf].bounds = bounds
                entries[entry(at: leaf)] = Entry(id: entries[entry(at: leaf)].id, bounds: bounds, order: entries[entry(at: leaf)].order)
            }
            let ancestors = Set(moved.flatMap { [nodes] leaf, _ in sequence(first: leaf) { nodes[$0].parent }.dropFirst() })
            ancestors.sorted(by: >).forEach { refit($0) }
        default: rebuild(OrderedDictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.bounds) }).merging(changes) { _, changed in changed }.filter { $0.value.isIndexable })
        }
    }

    public mutating func remove(_ ids: some Sequence<ID>) {
        let removed = Set(ids).filter { leaves[$0] != nil }
        switch removed.count {
        case 0: ()
        default: rebuild(OrderedDictionary(uniqueKeysWithValues: entries.lazy.filter { !removed.contains($0.id) }.map { ($0.id, $0.bounds) }))
        }
    }

    private func entry(at leaf: Int) -> Int {
        switch nodes[leaf].kind {
        case .leaf(let entry): entry
        case .branch: preconditionFailure("Node \(leaf) holds no entry")
        }
    }

    private mutating func refit(_ index: Int) {
        switch nodes[index].kind {
        case .branch(let left, let right): nodes[index].bounds = nodes[left].bounds.enclosing(nodes[right].bounds)
        case .leaf: ()
        }
    }

    private mutating func rebuild(_ items: OrderedDictionary<ID, CGRect>) {
        entries = items.enumerated().map { order, item in Entry(id: item.key, bounds: item.value.standardized, order: order) }
        nodes = []
        nodes.reserveCapacity(max(0, entries.count * 2 - 1))
        leaves = [:]
        var order = Array(entries.indices)
        _ = entries.isEmpty ? 0 : build(order.indices, of: &order, under: nil)
    }

    private mutating func build(_ range: Range<Int>, of order: inout [Int], under parent: Int?) -> Int {
        let node = nodes.count
        switch range.count {
        case 1:
            let entry = order[range.lowerBound]
            leaves[entries[entry].id] = node
            nodes.append(Node(parent: parent, bounds: entries[entry].bounds, kind: .leaf(entry: entry)))
        default:
            func spread(_ center: KeyPath<CGRect, CGFloat>) -> CGFloat {
                let centers: [CGFloat] = order[range].map { index in entries[index].bounds[keyPath: center] }
                return centers.minAndMax().map { ends in ends.max - ends.min } ?? 0
            }
            let axis: KeyPath<CGRect, CGFloat> = spread(\.midX) >= spread(\.midY) ? \.midX : \.midY
            order[range].sort { [entries] lhs, rhs in (entries[lhs].bounds[keyPath: axis], lhs) < (entries[rhs].bounds[keyPath: axis], rhs) }
            let middle = range.lowerBound + range.count / 2
            nodes.append(Node(parent: parent, bounds: .zero, kind: .branch(left: node, right: node)))
            let left = build(range.lowerBound..<middle, of: &order, under: node)
            let right = build(middle..<range.upperBound, of: &order, under: node)
            nodes[node].kind = .branch(left: left, right: right)
            refit(node)
        }
        return node
    }
}

extension SpatialIndex: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { lhs.entries == rhs.entries } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect {
    fileprivate var isIndexable: Bool { !isNull && !isInfinite && [origin.x, origin.y, size.width, size.height].allSatisfy(\.isFinite) }

    fileprivate func enclosing(_ other: Self) -> Self {
        let (minX, minY) = (min(minX, other.minX), min(minY, other.minY))
        return Self(x: minX, y: minY, width: max(maxX, other.maxX) - minX, height: max(maxY, other.maxY) - minY)
    }

    fileprivate func distance(to point: CGPoint) -> CGFloat { hypot(max(minX - point.x, 0, point.x - maxX), max(minY - point.y, 0, point.y - maxY)) }
}
