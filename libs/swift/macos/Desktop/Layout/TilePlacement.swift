internal import Algorithms
public import CoreGraphics
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

private struct TilePlacement<WindowID: Hashable & Sendable>: Sendable {
    struct Pair: Sendable {
        let axis: LayoutAxis
        let children: [TilePlacement]
        let index: Int

        var before: TilePlacement { children[index] }
        var after: TilePlacement { children[index + 1] }

        var position: Double {
            let edges = axis.edges
            return Double(before.bounds[keyPath: edges.far.coordinate] / 2 + after.bounds[keyPath: edges.near.coordinate] / 2)
        }

        static func nearer(_ best: (pair: Self, distance: Double)?, _ candidate: (pair: Self, distance: Double), tolerance: Double) -> (pair: Self, distance: Double)? {
            candidate.distance <= (best?.distance ?? tolerance) ? candidate : best
        }
    }

    struct Contact: Sendable {
        let frame: CGRect
        var edges: Set<Direction> = Set(Direction.allCases)
        var borders: [(side: Direction, pair: Pair)] = []

        func nearest(at point: CGPoint?, touching edge: Direction?, windowFrame: CGRect?, tolerance: Double) -> Pair? {
            let nearest: (pair: Pair, distance: Double)? = borders.lazy.filter { edge == nil || edge == $0.side }.reduce(nil) { best, border in
                let span = (windowFrame ?? frame).facing(border.side)
                let distance = point.map { point -> CGFloat in
                    let cursor = point.applying(border.side.outward)
                    return max(abs(cursor.x - span.maxX), span.minY - cursor.y, cursor.y - span.maxY)
                }
                return Pair.nearer(best, (border.pair, Double(distance ?? 0)), tolerance: tolerance)
            }
            return nearest?.pair
        }
    }

    let node: TilingNode<WindowID>
    let minimum: CGSize
    private(set) var bounds = CGRect.zero
    private(set) var children: [Self]
    private(set) var range = 0..<0
    private var extent = CGRect.null

    init(_ node: TilingNode<WindowID>, window: CGSize, gap: CGSize) {
        self.node = node
        switch node {
        case .stack: (minimum, children) = (window, [])
        case .container(let container):
            let measured = container.children.map { child in Self(child.node, window: window, gap: gap) }
            let extent = { (axis: LayoutAxis) -> CGFloat in
                let lengths = measured.lazy.map { child in child.minimum[keyPath: axis.length] }
                return container.arrangement.tiledAxis == axis ? lengths.reduce(gap[keyPath: axis.length] * CGFloat(max(0, lengths.count - 1)), +) : lengths.max() ?? 0
            }
            (minimum, children) = (CGSize(width: extent(.horizontal), height: extent(.vertical)), measured)
        }
    }

    private func pairs(along axis: LayoutAxis, in range: Range<Int>? = nil) -> some Sequence<Pair> {
        let selected = range?.clamped(to: children.indices) ?? children.indices
        return selected.dropLast().lazy.compactMap { index in children[index].range.isEmpty || children[index + 1].range.isEmpty ? nil : Pair(axis: axis, children: children, index: index) }
    }

    var balanced: TilingNode<WindowID> {
        switch node {
        case .stack: node
        case .container(let container): container.rebuilt { index, _ in .init(children[index].balanced, weight: children[index].minimum[keyPath: container.arrangement.axis.length]) }
        }
    }

    consuming func filling(_ bounds: CGRect, gap: CGSize, accordionOffset: Double, ids: inout OrderedSet<WindowID>, frames: inout [WindowID: CGRect]) -> Self {
        let start = ids.endIndex
        self.bounds = bounds
        switch node {
        case .stack(let stack):
            let visible: OrderedSet<WindowID> = bounds.isFiniteNonEmpty ? stack.members : []
            ids.formUnion(visible)
            frames.merge(visible.lazy.map { ($0, bounds) }) { first, _ in first }
        case .container(let container):
            children = container.placing(children, in: bounds, gap: gap, accordionOffset: accordionOffset) { child, area in
                child.filling(area, gap: gap, accordionOffset: accordionOffset, ids: &ids, frames: &frames)
            }
            extent = children.reduce(container.arrangement.tiledAxis == nil ? CGRect.null : bounds) { region, child in region.union(child.extent) }
        }
        range = start..<ids.endIndex
        return self
    }

    func nearest(at point: CGPoint?, touching edge: Direction?, tolerance: Double, reachFraction: Double) -> Pair? {
        func visit(_ placement: Self, best: (pair: Pair, distance: Double)?) -> (pair: Pair, distance: Double)? {
            let axis: LayoutAxis? =
                switch placement.node {
                case .container(let container) where (edge == nil || edge?.axis == container.arrangement.axis) && (point.map(placement.bounds.contains) ?? true): container.arrangement.tiledAxis
                case .stack, .container: nil
                }
            let nearest =
                axis.flatMap { axis -> (pair: Pair, distance: Double)? in
                    let reach = Double(min(placement.bounds.width, placement.bounds.height)) * reachFraction
                    let coordinate = point.map { Double($0[keyPath: axis.coordinate]) }
                    return placement.pairs(along: axis).reduce(best) { current, pair in
                        let distance = coordinate.map { abs($0 - pair.position) } ?? 0
                        return distance <= reach ? Pair.nearer(current, (pair, distance), tolerance: tolerance) : current
                    }
                } ?? best
            return placement.children.reduce(nearest) { current, child in (point.map(child.extent.contains) ?? true) ? visit(child, best: current) : current }
        }
        return visit(self, best: nil)?.pair
    }

    func contact(at position: Int) -> Contact {
        switch node {
        case .stack: return Contact(frame: bounds)
        case .container(let container):
            let index = children.partitioningIndex { $0.range.upperBound > position }
            let child = children[index]
            let inner = child.contact(at: position)
            let edges = inner.edges.filter { edge in
                let outermost = edge.sign > 0 ? child.range.upperBound == range.upperBound : child.range.lowerBound == range.lowerBound
                return outermost || !container.arrangement.steps(toward: edge, includingTabs: false)
            }
            let own: [(side: Direction, pair: Pair)] =
                container.arrangement.tiledAxis.map { axis in
                    pairs(along: axis, in: (index - 1)..<(index + 2)).compactMap { pair -> (side: Direction, pair: Pair)? in
                        let side = pair.index == index ? axis.edges.far : axis.edges.near
                        return inner.edges.contains(side) ? (side, pair) : nil
                    }
                } ?? []
            return Contact(frame: inner.frame, edges: edges, borders: own + inner.borders)
        }
    }
}

extension TilingNode {
    public struct Divider: Hashable, Sendable {
        public let axis: LayoutAxis
        public let position: Double
        public let before: Set<WindowID>
        public let after: Set<WindowID>
        let members: OrderedSet<WindowID>.UnorderedView
        private let lengths: SIMD2<Double>
        private let minima: SIMD2<Double>

        fileprivate init(_ pair: TilePlacement<WindowID>.Pair, ids: OrderedSet<WindowID>) {
            let (length, first, second) = (pair.axis.length, pair.before, pair.after)
            (axis, position, members) = (pair.axis, pair.position, ids.unordered)
            (before, after) = (Set(ids[first.range]), Set(ids[second.range]))
            lengths = SIMD2(Double(first.bounds.size[keyPath: length]), Double(second.bounds.size[keyPath: length]))
            minima = SIMD2(Double(first.minimum[keyPath: length]), Double(second.minimum[keyPath: length]))
        }

        public func edge(for id: WindowID) -> Direction? { before.contains(id) ? axis.edges.far : after.contains(id) ? axis.edges.near : nil }

        func ratio(movingTo point: CGPoint, from origin: CGPoint) -> Double? {
            let forward = axis.edges.far.outward
            let (total, least) = (lengths.sum(), pointwiseMin(lengths, minima))
            let leading = lengths.x + Double(point.applying(forward).x - origin.applying(forward).x)
            return total.isFinite && total > 0 && leading.isFinite ? min(max(least.x, leading), total - least.y) / total : nil
        }
    }

    public struct Layout: Sendable {
        public let frames: [WindowID: CGRect]
        private let root: TilePlacement<WindowID>
        private let ids: OrderedSet<WindowID>

        fileprivate init(_ root: TilePlacement<WindowID>, in bounds: CGRect, gap: CGSize, accordionOffset: Double) {
            var ids: OrderedSet<WindowID> = []
            var frames: [WindowID: CGRect] = [:]
            self.root = root.filling(bounds, gap: gap, accordionOffset: accordionOffset, ids: &ids, frames: &frames)
            (self.ids, self.frames) = (ids, frames)
        }

        public func divider(
            at point: CGPoint? = nil, tolerance: Double = 12, for window: WindowID? = nil, touching edge: Direction? = nil, windowFrame: CGRect? = nil, reachFraction: Double = 0.1
        ) -> Divider? {
            let pair =
                switch window {
                case let id?: ids.firstIndex(of: id).map(root.contact(at:))?.nearest(at: point, touching: edge, windowFrame: windowFrame, tolerance: tolerance)
                case nil: root.nearest(at: point, touching: edge, tolerance: tolerance, reachFraction: reachFraction)
                }
            return pair.map { Divider($0, ids: ids) }
        }

        public func dividers(for window: WindowID, touching edges: Set<Direction> = [], at point: CGPoint? = nil, tolerance: Double = 12, windowFrame: CGRect? = nil) -> [Divider] {
            ids.firstIndex(of: window).map { index in
                let contact = root.contact(at: index)
                return Direction.allCases.lazy.filter { edges.isEmpty || edges.contains($0) }.compactMap { edge in
                    contact.nearest(at: point, touching: edge, windowFrame: windowFrame, tolerance: tolerance).map { Divider($0, ids: ids) }
                }
            } ?? []
        }
    }

    public func layout(in bounds: CGRect, gap: CGSize = .zero, accordionOffset: Double = 24, minimumSize: CGSize = .zero) -> Layout {
        let spacing = gap.nonnegative
        return Layout(
            TilePlacement(self, window: minimumSize, gap: spacing), in: bounds.isFiniteNonEmpty ? bounds : .zero, gap: spacing, accordionOffset: accordionOffset.isFinite ? max(0, accordionOffset) : 0)
    }

    public func requiredSize(perWindow window: CGSize, gap: CGSize = .zero) -> CGSize { TilePlacement(self, window: window, gap: gap.nonnegative).minimum }

    func balanced() -> Self { TilePlacement(self, window: CGSize(width: 1, height: 1), gap: .zero).balanced }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension TilingNode.Container {
    fileprivate func placing(
        _ placements: [TilePlacement<WindowID>], in bounds: CGRect, gap: CGSize, accordionOffset: Double, _ fill: (TilePlacement<WindowID>, CGRect) -> TilePlacement<WindowID>
    ) -> [TilePlacement<WindowID>] {
        let forward = arrangement.axis.edges.far
        let along = bounds.facing(forward)
        return tracks(of: placements, in: along.minX..<along.maxX, gap: gap[keyPath: arrangement.axis.length], accordionOffset: accordionOffset).map { tracks in
            zip(placements, tracks).enumerated().map { index, entry in
                let (placement, track) = entry
                let end = index == tracks.count - 1 ? along.maxX : track.start + track.length
                return fill(placement, CGRect(x: track.start, y: along.minY, width: max(0, end - track.start), height: along.height).facing(forward))
            }
        } ?? placements.map { placement in fill(placement, bounds) }
    }

    private func tracks(of placements: [TilePlacement<WindowID>], in span: Range<CGFloat>, gap: CGFloat, accordionOffset: Double) -> [(start: Double, length: Double)]? {
        let (length, last) = (Double(span.upperBound - span.lowerBound), Double(max(0, children.count - 1)))
        switch arrangement.style?.kind {
        case nil, .tiles:
            let spacing = min(gap, length / max(1, last))
            let least = placements.lazy.map { placement in Double(placement.minimum[keyPath: arrangement.axis.length]) }
            let fits = least.reduce(spacing * last, +) <= length
            let spans = zip(children, least).map { child, minimum in SpanConstraint(min: fits ? minimum : 0, weight: child.weight) }
            return spans.spans(in: length, gap: spacing).stacked(from: span.lowerBound, gap: spacing)
        case .accordion:
            let strip = min(accordionOffset, length / (2 * Double(max(1, children.count))))
            return children.indices.map { index in index == activeIndex ? length - strip * last : strip }.stacked(from: span.lowerBound)
        case .tabbed, .stacked: return nil
        }
    }
}
