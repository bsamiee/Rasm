internal import Algorithms
public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

public enum Direction: String, Hashable, Codable, Sendable, CaseIterable {
    case left
    case right
    case up
    case down

    public var step: (dx: Int, dy: Int) { traits.step }
    public var opposite: Self { traits.opposite }
    public var axis: LayoutAxis { step.dx == 0 ? .vertical : .horizontal }
    public var rectEdge: CGRectEdge { traits.rectEdge }

    var sign: Int { step.dx + step.dy }
    var coordinate: KeyPath<CGRect, CGFloat> { traits.coordinate }

    var outward: CGAffineTransform {
        let (x, y) = step
        return CGAffineTransform(a: CGFloat(x), b: CGFloat(abs(y)), c: CGFloat(y), d: CGFloat(abs(x)), tx: 0, ty: 0)
    }

    private var traits: (step: (dx: Int, dy: Int), opposite: Self, rectEdge: CGRectEdge, coordinate: KeyPath<CGRect, CGFloat>) {
        switch self {
        case .left: ((-1, 0), .right, .minXEdge, \.minX)
        case .right: ((1, 0), .left, .maxXEdge, \.maxX)
        case .up: ((0, -1), .down, .minYEdge, \.minY)
        case .down: ((0, 1), .up, .maxYEdge, \.maxY)
        }
    }

    package func displacement(_ distance: Double) -> CGVector { CGVector(dx: Double(step.dx) * distance, dy: Double(step.dy) * distance) }
}

public enum LayoutAxis: String, Hashable, Codable, Sendable, CaseIterable {
    case horizontal
    case vertical

    public init(splitting rect: CGRect, at cursor: CGPoint? = nil) {
        let spread: (horizontal: CGFloat, vertical: CGFloat) =
            cursor.flatMap { point in rect.contains(point) ? point : nil }.map { point in
                (horizontal: abs(point.x - rect.midX) / max(1, rect.width), vertical: abs(point.y - rect.midY) / max(1, rect.height))
            } ?? (horizontal: rect.width, vertical: rect.height)
        self = spread.horizontal >= spread.vertical ? .horizontal : .vertical
    }

    public var opposite: Self { traits.opposite }
    package var length: KeyPath<CGSize, CGFloat> { traits.length }
    package var center: KeyPath<CGRect, CGFloat> { traits.center }
    package var edges: (near: Direction, far: Direction) { traits.edges }

    private var traits: (opposite: Self, length: KeyPath<CGSize, CGFloat>, center: KeyPath<CGRect, CGFloat>, edges: (near: Direction, far: Direction)) {
        switch self {
        case .horizontal: (.vertical, \.width, \.midX, (.left, .right))
        case .vertical: (.horizontal, \.height, \.midY, (.up, .down))
        }
    }

    func point(_ value: CGFloat) -> CGPoint { CGPoint(x: value, y: 0).applying(edges.far.outward) }
}

public enum DisplayOverlap: Equatable, Sendable {
    case inside
    case contains
    case partial(area: Double)
    case disjoint
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGFloat {
    public func pixelAligned(scale: CGFloat) -> CGFloat {
        let resolvedScale = scale.isFinite && scale > 0 ? scale : 1
        return (self * resolvedScale).rounded() / resolvedScale
    }
}

extension CGPoint {
    public var isFinite: Bool { x.isFinite && y.isFinite }

    public func clamped(to limits: CGRect) -> CGPoint { CGPoint(x: min(max(x, limits.minX), limits.maxX), y: min(max(y, limits.minY), limits.maxY)) }
    public func pixelAligned(scale: CGFloat) -> CGPoint { CGPoint(x: x.pixelAligned(scale: scale), y: y.pixelAligned(scale: scale)) }
}

extension CGVector { public var finiteOrZero: CGVector { CGVector(dx: dx.isFinite ? dx : 0, dy: dy.isFinite ? dy : 0) } }

extension CGSize {
    public var isFinite: Bool { width.isFinite && height.isFinite }
    public var isPositiveFinite: Bool { isFinite && width > 0 && height > 0 }

    package func capped(to room: Self?) -> Self { Self(width: min(width, room?.width ?? .infinity), height: min(height, room?.height ?? .infinity)) }
}

extension CGRect {
    public var isFiniteNonEmpty: Bool { !isEmpty && !isInfinite && minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite }

    public func flippedTopLeft(in container: CGRect) -> CGRect { CGRect(x: minX - container.minX, y: container.maxY - maxY, width: width, height: height) }

    public func pixelAligned(scale: CGFloat) -> CGRect {
        let near = CGPoint(x: minX, y: minY).pixelAligned(scale: scale)
        let far = CGPoint(x: maxX, y: maxY).pixelAligned(scale: scale)
        return CGRect(origin: near, size: CGSize(width: max(0, far.x - near.x), height: max(0, far.y - near.y)))
    }

    public func clamped(to bounds: CGRect, minSize: CGSize = .zero) -> CGRect {
        let size = CGSize(width: min(bounds.width, max(minSize.width, width)), height: min(bounds.height, max(minSize.height, height)))
        return CGRect(origin: CGPoint(x: min(max(minX, bounds.minX), bounds.maxX - size.width), y: min(max(minY, bounds.minY), bounds.maxY - size.height)), size: size)
    }

    public func normalized(in bounds: CGRect) -> CGRect {
        bounds.width > 0 && bounds.height > 0
            ? CGRect(x: (minX - bounds.minX) / bounds.width, y: (minY - bounds.minY) / bounds.height, width: width / bounds.width, height: height / bounds.height) : .zero
    }

    public func denormalized(in bounds: CGRect) -> CGRect {
        CGRect(x: bounds.minX + minX * bounds.width, y: bounds.minY + minY * bounds.height, width: width * bounds.width, height: height * bounds.height)
    }

    public func interpolated(to target: CGRect, at fraction: Double) -> CGRect {
        let mix = { (side: KeyPath<CGRect, CGFloat>) -> CGFloat in self[keyPath: side] * (1 - fraction) + target[keyPath: side] * fraction }
        return CGRect(x: mix(\.origin.x), y: mix(\.origin.y), width: mix(\.size.width), height: mix(\.size.height))
    }

    public func overlap(with bounds: CGRect) -> DisplayOverlap {
        switch (bounds.contains(self), contains(bounds), overlapArea(with: bounds) ?? 0) {
        case (true, _, _): .inside
        case (false, true, _): .contains
        case (false, false, let area) where area > 0: .partial(area: area)
        case (false, false, _): .disjoint
        }
    }

    public func neighbor<ID>(toward direction: Direction, among frames: some Sequence<(id: ID, frame: CGRect)>, minimumTravel: Double = 0.5) -> ID? {
        let source = facing(direction)
        return frames.lazy.map { candidate in (id: candidate.id, frame: candidate.frame.facing(direction)) }.filter { candidate in candidate.frame.midX - source.midX > minimumTravel }.min {
            lhs, rhs in hypot(lhs.frame.midX - source.midX, lhs.frame.midY - source.midY) < hypot(rhs.frame.midX - source.midX, rhs.frame.midY - source.midY)
        }?.id
    }

    public func moved(beyond edge: Direction, of bounds: CGRect, peek: CGFloat, avoiding others: [CGRect] = []) -> CGRect {
        let place = { (side: Direction) -> CGRect in
            let (rect, limit) = (facing(side), bounds.facing(side))
            return CGRect(x: limit.maxX - peek, y: rect.minY, width: rect.width, height: rect.height).applying(side.outward.inverted())
        }
        let requested = place(edge)
        let covered = { (frame: CGRect) in others.reduce(0.0) { area, other in area + (frame.overlapArea(with: other) ?? 0) } }
        let area = covered(requested)
        return area == 0
            ? requested
            : Direction.allCases.lazy.filter { $0 != edge }.reduce((frame: requested, area: area)) { best, side in
                let candidate = place(side)
                let overlap = covered(candidate)
                return overlap < best.area ? (candidate, overlap) : best
            }.frame
    }

    package func facing(_ direction: Direction) -> CGRect { applying(direction.outward) }

    func verticalOverlap(with other: CGRect) -> (shared: CGFloat, shorter: CGFloat) { (min(maxY, other.maxY) - max(minY, other.minY), min(height, other.height)) }

    func overlapArea(with other: CGRect) -> Double? {
        let shared = intersection(other)
        return shared.isNull ? nil : Double(shared.width * shared.height)
    }
}

extension CGAffineTransform { public static var quartzToAppKit: Self { Self(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGDisplayBounds(CGMainDisplayID()).height) } }

extension Collection<CGRect> { var gridLines: (x: [CGFloat], y: [CGFloat]) { (Set(lazy.flatMap { [$0.minX, $0.maxX] }).sorted(), Set(lazy.flatMap { [$0.minY, $0.maxY] }).sorted()) } }

extension Collection<Double> {
    func stacked(from origin: Double = 0, gap: Double = 0) -> [(start: Double, length: Double)] {
        zip(lazy.reductions(origin) { start, length in start + (length + gap) }, self).map { start, length in (start: start, length: length) }
    }
}
