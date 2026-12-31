internal import Algorithms
public import CoreGraphics
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

private struct TilePlacement<WindowID: Hashable & Sendable>: Sendable {
    struct Pair: Sendable {
        let axis: LayoutAxis
        let before: TilePlacement
        let after: TilePlacement

        var position: Double { Double(before.bounds[keyPath: axis.edges.far.coordinate] + after.bounds[keyPath: axis.edges.near.coordinate]) / 2 }
    }

    struct Border: Sendable {
        let side: Direction
        let pair: Pair
    }

    struct Contact: Sendable {
        let frame: CGRect
        var edges: Set<Direction> = Set(Direction.allCases)
        var borders: [Border] = []
    }

    struct Candidate: Sendable {
        let pair: Pair
        let distance: Double
        let reach: Double
    }

    let node: TilingNode<WindowID>
    let minimum: CGSize
    private(set) var bounds = CGRect.zero
    private(set) var children: [Self]

    init(_ node: TilingNode<WindowID>, window: CGSize, gap: Double) {
        self.node = node
        switch node {
        case .stack: (minimum, children) = (window, [])
        case .container(let container):
            let measured = container.children.map { child in Self(child.node, window: window, gap: gap) }
            let extent = { (axis: LayoutAxis) -> CGFloat in
                let lengths = measured.lazy.map { child in child.minimum[keyPath: axis.length] }
                return container.arrangement.tiledAxis == axis ? lengths.reduce(CGFloat(max(0, gap)) * CGFloat(max(0, lengths.count - 1)), +) : lengths.max() ?? 0
            }
            (minimum, children) = (CGSize(width: extent(.horizontal), height: extent(.vertical)), measured)
        }
    }

    consuming func filling(_ bounds: CGRect, gap: Double, accordionOffset: Double) -> Self {
        let areas: [CGRect] =
            switch node {
            case .stack: []
            case .container(let container): container.areas(in: bounds, gap: gap, accordionOffset: accordionOffset, minima: children.map(\.minimum))
            }
        self.bounds = bounds
        children = zip(children, areas).map { child, area in child.filling(area, gap: gap, accordionOffset: accordionOffset) }
        return self
    }

    var all: some Sequence<Self> {
        sequence(state: [self]) { pending in
            pending.popLast().map { placement in
                pending.append(contentsOf: placement.children.reversed())
                return placement
            }
        }
    }

    var members: OrderedSet<WindowID> {
        switch node {
        case .stack(let stack) where !bounds.isEmpty: stack.members
        case .stack, .container: []
        }
    }

    var pairs: some Sequence<Pair> {
        let axis: LayoutAxis? =
            switch node {
            case .stack: nil
            case .container(let container): container.arrangement.tiledAxis
            }
        return children.adjacentPairs().lazy.compactMap { before, after in axis.map { axis in Pair(axis: axis, before: before, after: after) } }
    }

    private func contact(with id: WindowID) -> Contact? {
        switch node {
        case .stack: return members.contains(id) ? Contact(frame: bounds) : nil
        case .container(let container):
            let held: (index: Int, contact: Contact)? = children.indexed().firstNonNil { index, child in child.contact(with: id).map { contact in (index, contact) } }
            return held.map { index, inner -> Contact in
                let visible = children.indices.filter { child in !children[child].bounds.isEmpty }
                let edges = inner.edges.filter { edge in
                    let outermost = edge.sign > 0 ? visible.last : visible.first
                    return index == outermost || !container.arrangement.steps(toward: edge, includingTabs: false)
                }
                let own = pairs.enumerated().compactMap { first, pair -> Border? in
                    let side = first == index ? pair.axis.edges.far : pair.axis.edges.near
                    return (index - 1...index).contains(first) && inner.edges.contains(side) ? Border(side: side, pair: pair) : nil
                }
                return Contact(frame: inner.frame, edges: edges, borders: own + inner.borders)
            }
        }
    }

    func candidates(at point: CGPoint?, bordering window: WindowID, touching edge: Direction?, windowFrame: CGRect?, tolerance: Double) -> [Candidate] {
        contact(with: window).map { contact in
            contact.borders.filter { border in edge == nil || edge == border.side }.map { border -> Candidate in
                let span = (windowFrame ?? contact.frame).facing(border.side)
                let distance = point.map { point -> CGFloat in
                    let cursor = point.applying(border.side.outward)
                    return max(abs(cursor.x - span.maxX), span.minY - cursor.y, cursor.y - span.maxY)
                }
                return Candidate(pair: border.pair, distance: Double(distance ?? 0), reach: tolerance)
            }
        } ?? []
    }

    func candidates(at point: CGPoint?, along axis: LayoutAxis?, tolerance: Double, reachFraction: Double) -> [Candidate] {
        all.filter { placement in point.map { point in placement.bounds.contains(point) } ?? true }.flatMap { placement -> [Candidate] in
            let reach = Double(min(placement.bounds.width, placement.bounds.height)) * reachFraction
            return placement.pairs.filter { pair in axis == nil || axis == pair.axis }.map { pair -> Candidate in
                let distance = point.map { point in abs(Double(point.applying(pair.axis.edges.far.outward).x) - pair.position) }
                return Candidate(pair: pair, distance: distance ?? 0, reach: min(tolerance, reach))
            }
        }
    }

    var balanced: TilingNode<WindowID> {
        switch node {
        case .stack: node
        case .container(let container):
            container.rebuilt { index, _ in .init(children[index].balanced, weight: children[index].minimum[keyPath: container.arrangement.axis.length]) }
        }
    }
}

extension TilingNode {
    public struct Divider: Hashable, Sendable {
        public let axis: LayoutAxis
        public let position: Double
        let members: Set<WindowID>
        let before: Set<WindowID>
        let after: Set<WindowID>
        private let lengths: SIMD2<Double>
        private let minima: SIMD2<Double>

        fileprivate init(_ pair: TilePlacement<WindowID>.Pair, among members: Set<WindowID>) {
            let (length, sides) = (pair.axis.length, [pair.before, pair.after])
            (axis, position, self.members, before, after) = (pair.axis, pair.position, members, Set(pair.before.node.windowIDs), Set(pair.after.node.windowIDs))
            (lengths, minima) = (SIMD2(sides.map { side in Double(side.bounds.size[keyPath: length]) }), SIMD2(sides.map { side in Double(side.minimum[keyPath: length]) }))
        }

        public func edge(for id: WindowID) -> Direction? { before.contains(id) ? axis.edges.far : after.contains(id) ? axis.edges.near : nil }

        func ratio(movingTo point: CGPoint, from origin: CGPoint) -> Double? {
            let forward = axis.edges.far.outward
            let (total, least) = (lengths.sum(), pointwiseMin(lengths, minima))
            let leading = lengths.x + Double(point.applying(forward).x - origin.applying(forward).x)
            return total > 0 ? min(max(least.x, leading), total - least.y) / total : nil
        }
    }

    public struct Layout: Sendable {
        public let frames: [WindowID: CGRect]
        private let root: TilePlacement<WindowID>

        fileprivate init(_ root: TilePlacement<WindowID>) {
            self.root = root
            frames = Dictionary(root.all.lazy.flatMap { placement in placement.members.map { id in (id, placement.bounds) } }) { _, last in last }
        }

        public func divider(
            at point: CGPoint? = nil, tolerance: Double = 12, for window: WindowID? = nil, touching edge: Direction? = nil, windowFrame: CGRect? = nil, reachFraction: Double = 0.1
        ) -> Divider? {
            let candidates =
                switch window {
                case let window?: root.candidates(at: point, bordering: window, touching: edge, windowFrame: windowFrame, tolerance: tolerance)
                case nil: root.candidates(at: point, along: edge?.axis, tolerance: tolerance, reachFraction: reachFraction)
                }
            let nearest: TilePlacement<WindowID>.Candidate? = candidates.reduce(nil) { best, candidate in
                candidate.distance <= min(candidate.reach, best?.distance ?? .infinity) ? candidate : best
            }
            return nearest.map { nearest in Divider(nearest.pair, among: Set(root.node.windowIDs)) }
        }
    }

    public func layout(in bounds: CGRect, gap: Double = 0, accordionOffset: Double = 24, minimumSize: CGSize = .zero) -> Layout {
        Layout(TilePlacement(self, window: minimumSize, gap: gap).filling(bounds, gap: gap, accordionOffset: accordionOffset))
    }

    public func requiredSize(perWindow window: CGSize, gap: Double = 0) -> CGSize { TilePlacement(self, window: window, gap: gap).minimum }

    func balanced() -> Self { TilePlacement(self, window: CGSize(width: 1, height: 1), gap: 0).balanced }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension TilingNode.Container {
    fileprivate func areas(in bounds: CGRect, gap: Double, accordionOffset: Double, minima: [CGSize]) -> [CGRect] {
        let forward = arrangement.axis.edges.far
        let along = bounds.facing(forward)
        let (length, last) = (Double(along.width), Double(max(0, children.count - 1)))
        let spacing = min(max(0, gap), length / max(1, last))
        let strip = min(max(0, accordionOffset), length / max(2, (last + 1) * 2))
        let least = minima.map { minimum in Double(minimum[keyPath: arrangement.axis.length]) }
        let fits = least.reduce(spacing * last, +) <= length
        let tracks: [(start: Double, length: Double)]? =
            switch arrangement.style?.kind {
            case nil, .tiles:
                zip(children, least).map { child, minimum in SpanConstraint(min: fits ? minimum : 0, weight: child.weight) }.spans(in: length, gap: spacing).stacked(from: along.minX, gap: spacing)
            case .accordion: children.indices.map { index in index == activeIndex ? length - strip * last : strip }.stacked(from: along.minX)
            case .tabbed, .stacked: nil
            }
        return tracks.map { tracks in
            tracks.indexed().map { index, track in
                let end = index == tracks.indices.last ? along.maxX : track.start + track.length
                return CGRect(x: track.start, y: along.minY, width: max(0, end - track.start), height: along.height).facing(forward)
            }
        } ?? children.map { _ in bounds }
    }
}
