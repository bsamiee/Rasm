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

    public func displacement(_ distance: Double) -> CGVector { CGVector(dx: Double(step.dx) * distance, dy: Double(step.dy) * distance) }
}

public enum LayoutAxis: String, Hashable, Codable, Sendable, CaseIterable {
    case horizontal
    case vertical

    public init(splitting rect: CGRect, at cursor: CGPoint? = nil) {
        let spread: (horizontal: CGFloat, vertical: CGFloat) =
            cursor.flatMap { point in rect.contains(point) ? point : nil }.map { point in (horizontal: abs(point.x - rect.midX) / rect.width, vertical: abs(point.y - rect.midY) / rect.height) } ?? (
                horizontal: rect.width, vertical: rect.height
            )
        self = spread.horizontal >= spread.vertical ? .horizontal : .vertical
    }

    public var opposite: Self { traits.opposite }
    public var length: KeyPath<CGSize, CGFloat> { traits.length }
    public var center: KeyPath<CGRect, CGFloat> { traits.center }
    public var edges: (near: Direction, far: Direction) { traits.edges }

    private var traits: (opposite: Self, length: KeyPath<CGSize, CGFloat>, center: KeyPath<CGRect, CGFloat>, edges: (near: Direction, far: Direction)) {
        switch self {
        case .horizontal: (.vertical, \.width, \.midX, (.left, .right))
        case .vertical: (.horizontal, \.height, \.midY, (.up, .down))
        }
    }

    func point(_ value: CGFloat) -> CGPoint { self == .horizontal ? CGPoint(x: value, y: 0) : CGPoint(x: 0, y: value) }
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
        let result = (self * resolvedScale).rounded() / resolvedScale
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
    public var isPositiveFinite: Bool { isFinite && width > 0 && height > 0 }

    public func capped(to room: Self?) -> Self { Self(width: min(width, room?.width ?? .infinity), height: min(height, room?.height ?? .infinity)) }
}

extension CGRect {
    public var isFiniteNonEmpty: Bool { !isEmpty && !isInfinite && origin.isFinite && size.isFinite && minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite }

    var areaMagnitude: (exponent: Int, significand: CGFloat) {
        switch width * height {
        case let area where area.isNormal: return (area.exponent, area.significand)
        case _ where size.isPositiveFinite:
            let product = width.significand * height.significand
            return (width.exponent + height.exponent + product.exponent, product.significand)
        default: return (.min, 0)
        }
    }

    public func flippedTopLeft(in container: CGRect) -> CGRect { CGRect(x: minX - container.minX, y: container.maxY - maxY, width: width, height: height) }

    public func pixelAligned(scale: CGFloat) -> CGRect {
        let near = CGPoint(x: minX, y: minY).pixelAligned(scale: scale)
        let far = CGPoint(x: maxX, y: maxY).pixelAligned(scale: scale)
        return CGRect(origin: near, size: CGSize(width: max(0, far.x - near.x), height: max(0, far.y - near.y)))
    }

    public func pixelAligned(on display: Display, options: AlignmentOptions = .alignAllEdgesNearest) -> CGRect {
        let (origin, scale) = (display.bounds.origin, display.effectiveScale)
        let pixels = CGRect(x: (minX - origin.x) * scale, y: (minY - origin.y) * scale, width: width * scale, height: height * scale)
        switch pixels {
        case _ where pixels.isFiniteNonEmpty && scale > 0:
            let aligned = NSIntegralRectWithOptions(pixels, options.union(.alignRectFlipped))
            let result = CGRect(x: origin.x + aligned.minX / scale, y: origin.y + aligned.minY / scale, width: aligned.width / scale, height: aligned.height / scale)
            return result.origin.isFinite && result.size.isFinite ? result : self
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
            return frame.isFiniteNonEmpty ? frame : nil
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

    public func neighbor<ID>(toward direction: Direction, among frames: some Sequence<(id: ID, frame: CGRect)>, minimumTravel: Double = 0.5) -> ID? {
        let source = facing(direction)
        return frames.lazy.compactMap { candidate -> (id: ID, distance: CGFloat)? in
            let frame = candidate.frame.facing(direction)
            let travel = frame.midX - source.midX
            return travel > minimumTravel ? (candidate.id, hypot(travel, frame.midY - source.midY)) : nil
        }.min { lhs, rhs in lhs.distance < rhs.distance }?.id
    }

    public func moved(beyond edge: Direction, of bounds: CGRect, peek: CGFloat, avoiding others: [CGRect] = []) -> CGRect { placement(beyond: edge, of: bounds, avoiding: others) { _ in peek }.frame }

    func placement(beyond edge: Direction, of bounds: CGRect, avoiding others: [CGRect], peek: (Direction) -> CGFloat) -> (edge: Direction, frame: CGRect) {
        func place(_ side: Direction) -> CGRect {
            let rect = facing(side)
            return CGRect(x: bounds.facing(side).maxX - peek(side), y: rect.minY, width: rect.width, height: rect.height).unfacing(side)
        }
        let covered = { (frame: CGRect) in others.reduce(0.0) { area, other in area + (frame.overlapArea(with: other) ?? 0) } }
        let requested = place(edge)
        let area = covered(requested)
        switch area {
        case 0: return (edge, requested)
        default:
            let best = Direction.allCases.lazy.filter { $0 != edge }.reduce((edge: edge, frame: requested, area: area)) { best, side in
                let frame = place(side)
                let overlap = covered(frame)
                return overlap < best.area ? (side, frame, overlap) : best
            }
            return (best.edge, best.frame)
        }
    }

    public func facing(_ direction: Direction) -> CGRect {
        switch direction {
        case _ where isNull: .null
        case .left: CGRect(x: -maxX, y: minY, width: width, height: height)
        case .right: standardized
        case .up: CGRect(x: -maxY, y: minX, width: height, height: width)
        case .down: CGRect(x: minY, y: minX, width: height, height: width)
        }
    }

    public func unfacing(_ direction: Direction) -> CGRect { direction == .up && !isNull ? CGRect(x: minY, y: -maxX, width: height, height: width) : facing(direction) }

    func verticalOverlap(with other: CGRect) -> (shared: CGFloat, shorter: CGFloat) { (min(maxY, other.maxY) - max(minY, other.minY), min(height, other.height)) }

    func overlapArea(with other: CGRect) -> Double? {
        let shared = intersection(other)
        return shared.isNull ? nil : Double(shared.width * shared.height)
    }
}

extension CGAffineTransform { public static var quartzToAppKit: Self { Self(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGDisplayBounds(CGMainDisplayID()).height) } }

extension Collection<CGRect> {
    func gridLines(along axis: LayoutAxis) -> [CGFloat] {
        switch axis {
        case .horizontal: Set(chain(lazy.map(\.minX), lazy.map(\.maxX))).sorted()
        case .vertical: Set(chain(lazy.map(\.minY), lazy.map(\.maxY))).sorted()
        }
    }
}

extension Collection<Double> {
    func stacked(from origin: Double = 0, gap: Double = 0) -> [(start: Double, length: Double)] {
        zip(lazy.reductions(origin) { start, length in start + (length + gap) }, self).map { start, length in (start: start, length: length) }
    }
}
