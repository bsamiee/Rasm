internal import Algorithms
public import CoreGraphics
public import Foundation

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

    var outward: CGAffineTransform {
        let (x, y) = step
        return CGAffineTransform(a: CGFloat(x), b: CGFloat(abs(y)), c: CGFloat(y), d: CGFloat(abs(x)), tx: 0, ty: 0)
    }

    var sign: Int { step.dx + step.dy }
    var coordinate: KeyPath<CGRect, CGFloat> { traits.coordinate }

    private var traits: (step: (dx: Int, dy: Int), opposite: Self, rectEdge: CGRectEdge, coordinate: KeyPath<CGRect, CGFloat>) {
        switch self {
        case .left: ((-1, 0), .right, .minXEdge, \.minX)
        case .right: ((1, 0), .left, .maxXEdge, \.maxX)
        case .up: ((0, -1), .down, .minYEdge, \.minY)
        case .down: ((0, 1), .up, .maxYEdge, \.maxY)
        }
    }

    public func distance(from point: CGPoint, to bounds: CGRect) -> CGFloat { (bounds[keyPath: coordinate] - point[keyPath: axis.coordinate]) * CGFloat(sign) }
    public func displacement(_ distance: Double) -> CGVector { CGVector(dx: Double(step.dx) * distance, dy: Double(step.dy) * distance) }
}

public enum LayoutAxis: String, Hashable, Codable, Sendable, CaseIterable {
    case horizontal
    case vertical

    public init(splitting rect: CGRect, at cursor: CGPoint? = nil) {
        let spread =
            switch cursor {
            case let point? where rect.contains(point): CGSize(width: abs(point.x - rect.midX) / rect.width, height: abs(point.y - rect.midY) / rect.height)
            case .some, nil: rect.size
            }
        self = spread.width >= spread.height ? .horizontal : .vertical
    }

    public var opposite: Self { traits.opposite }
    public var edges: (near: Direction, far: Direction) { traits.edges }
    public var coordinate: WritableKeyPath<CGPoint, CGFloat> { traits.coordinate }
    public var length: WritableKeyPath<CGSize, CGFloat> { traits.length }
    public var delta: WritableKeyPath<CGVector, CGFloat> { traits.delta }
    public var center: KeyPath<CGRect, CGFloat> { traits.center }

    private var traits:
        (
            opposite: Self, edges: (near: Direction, far: Direction), coordinate: WritableKeyPath<CGPoint, CGFloat>, length: WritableKeyPath<CGSize, CGFloat>,
            delta: WritableKeyPath<CGVector, CGFloat>, center: KeyPath<CGRect, CGFloat>
        )
    {
        switch self {
        case .horizontal: (.vertical, (.left, .right), \.x, \.width, \.dx, \.midX)
        case .vertical: (.horizontal, (.up, .down), \.y, \.height, \.dy, \.midY)
        }
    }

    public func point(_ value: CGFloat, cross: CGFloat = 0) -> CGPoint { self == .horizontal ? CGPoint(x: value, y: cross) : CGPoint(x: cross, y: value) }
}

public enum DisplayOverlap: Equatable, Sendable {
    case inside
    case contains
    case partial(area: Double)
    case disjoint
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BinaryFloatingPoint { var positiveFinite: Self? { isFinite && self > 0 ? self : nil } }

extension CGFloat {
    public func pixelAligned(scale: CGFloat, rounding rule: FloatingPointRoundingRule = .toNearestOrAwayFromZero) -> CGFloat {
        let resolvedScale = scale.positiveFinite ?? 1
        let result = (self * resolvedScale).rounded(rule) / resolvedScale
        return result.isFinite ? result : self
    }
}

extension CGPoint {
    public var isFinite: Bool { x.isFinite && y.isFinite }

    public func clamped(to limits: CGRect) -> CGPoint { CGPoint(x: min(max(x, limits.minX), limits.maxX), y: min(max(y, limits.minY), limits.maxY)) }
    public func pixelAligned(scale: CGFloat) -> CGPoint { CGPoint(x: x.pixelAligned(scale: scale), y: y.pixelAligned(scale: scale)) }
}

extension CGVector {
    public var isFinite: Bool { dx.isFinite && dy.isFinite }
    public var finiteOrZero: CGVector { CGVector(dx: dx.isFinite ? dx : 0, dy: dy.isFinite ? dy : 0) }
}

extension CGSize {
    public var isFinite: Bool { width.isFinite && height.isFinite }
    var nonnegative: Self { Self(width: width.positiveFinite ?? 0, height: height.positiveFinite ?? 0) }
    public var isPositiveFinite: Bool { isFinite && width > 0 && height > 0 }

    public func capped(to room: Self?) -> Self { Self(width: min(width, room?.width ?? .infinity), height: min(height, room?.height ?? .infinity)) }
}

extension CGRect {
    public var isFiniteNonEmpty: Bool { !isEmpty && !isInfinite && origin.isFinite && size.isFinite && minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite }
    public var finiteNonEmpty: Self? { isFiniteNonEmpty ? self : nil }

    var areaMagnitude: (exponent: Int, significand: CGFloat) {
        switch width * height {
        case let area where area.isNormal: return (area.exponent, area.significand)
        case _ where size.isPositiveFinite:
            let product = width.significand * height.significand
            return (width.exponent + height.exponent + product.exponent, product.significand)
        default: return (.min, 0)
        }
    }

    public func flipped(in container: CGRect, along axes: Set<LayoutAxis> = [.vertical]) -> CGRect {
        CGRect(x: axes.contains(.horizontal) ? container.maxX - maxX : minX - container.minX, y: axes.contains(.vertical) ? container.maxY - maxY : minY - container.minY, width: width, height: height)
    }

    public func pixelAligned(scale: CGFloat) -> CGRect {
        let near = CGPoint(x: minX, y: minY).pixelAligned(scale: scale)
        let far = CGPoint(x: maxX, y: maxY).pixelAligned(scale: scale)
        return CGRect(origin: near, size: CGSize(width: max(0, far.x - near.x), height: max(0, far.y - near.y)))
    }

    public func pixelAligned(scale: CGSize, origin: CGPoint = .zero, options: AlignmentOptions = [.alignAllEdgesNearest, .alignRectFlipped]) -> CGRect {
        let transform = CGAffineTransform(scaleX: scale.width, y: scale.height).translatedBy(x: -origin.x, y: -origin.y)
        let pixels = applying(transform)
        switch pixels {
        case _ where scale.isPositiveFinite && pixels.isFiniteNonEmpty:
            let aligned = NSIntegralRectWithOptions(pixels, options).applying(transform.inverted())
            return aligned.origin.isFinite && aligned.size.isFinite ? aligned : self
        default: return self
        }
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

    public func mapped(from source: CGRect, to destination: CGRect) -> CGRect? {
        switch destination {
        case _ where !isFiniteNonEmpty || !source.isFiniteNonEmpty || !destination.isFiniteNonEmpty: return nil
        case source: return self
        default:
            let frame = source.size == destination.size ? offsetBy(dx: destination.minX - source.minX, dy: destination.minY - source.minY) : normalized(in: source).denormalized(in: destination)
            return frame.finiteNonEmpty
        }
    }

    public func interpolated(to target: CGRect, at fraction: Double) -> CGRect {
        let mix = { (start: CGFloat, end: CGFloat) in start * (1 - fraction) + end * fraction }
        return CGRect(x: mix(origin.x, target.origin.x), y: mix(origin.y, target.origin.y), width: mix(size.width, target.size.width), height: mix(size.height, target.size.height))
    }

    public func overlap(with bounds: CGRect) -> DisplayOverlap {
        switch (bounds.contains(self), contains(bounds), overlapArea(with: bounds) ?? 0) {
        case (true, _, _): .inside
        case (false, true, _): .contains
        case (false, false, let area) where area > 0: .partial(area: area)
        case (false, false, _): .disjoint
        }
    }

    public func neighbor<ID>(toward direction: Direction, among frames: some Sequence<(id: ID, frame: CGRect)>, minimumTravel: Double = 0) -> ID? {
        let source = facing(direction)
        return frames.lazy.compactMap { candidate -> (id: ID, distance: CGFloat)? in
            let frame = candidate.frame.facing(direction)
            let travel = frame.midX - source.midX
            return travel > minimumTravel ? (candidate.id, hypot(travel, frame.midY - source.midY)) : nil
        }.min { lhs, rhs in lhs.distance < rhs.distance }?.id
    }

    public func placement(
        beyond edge: Direction, of bounds: CGRect, avoiding others: [CGRect] = [], fallbackEdges: [Direction] = Direction.allCases, exposing extent: (Direction) -> CGFloat
    ) -> (edge: Direction, frame: CGRect) {
        let candidates = chain([edge], fallbackEdges).uniqued().map { side -> (edge: Direction, frame: CGRect, covered: Double) in
            let shift = side.displacement(bounds.facing(side).maxX - extent(side) - facing(side).minX)
            let frame = offsetBy(dx: shift.dx, dy: shift.dy)
            return (side, frame, others.reduce(0.0) { area, other in area + (frame.overlapArea(with: other) ?? 0) })
        }
        return candidates.min { lhs, rhs in lhs.covered < rhs.covered }.map { ($0.edge, $0.frame) } ?? (edge, self)
    }

    public func facing(_ direction: Direction) -> CGRect { applying(direction.outward) }

    func verticalOverlap(with other: CGRect) -> (shared: CGFloat, shorter: CGFloat) { (min(maxY, other.maxY) - max(minY, other.minY), min(height, other.height)) }

    func overlapArea(with other: CGRect) -> Double? {
        let shared = intersection(other)
        return shared.isNull ? nil : Double(shared.width * shared.height)
    }
}

extension CGAffineTransform { public static func verticalFlip(height: CGFloat) -> Self { Self(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: height) } }

extension Collection<CGRect> {
    func gridLines(along axis: LayoutAxis) -> [CGFloat] {
        let edges = axis.edges
        return Set(chain(lazy.map { $0[keyPath: edges.near.coordinate] }, lazy.map { $0[keyPath: edges.far.coordinate] })).sorted()
    }
}

extension Collection<Double> {
    func stacked(from origin: Double = 0, gap: Double = 0) -> [(start: Double, length: Double)] {
        zip(lazy.reductions(origin) { start, length in start + (length + gap) }, self).map { start, length in (start: start, length: length) }
    }
}
