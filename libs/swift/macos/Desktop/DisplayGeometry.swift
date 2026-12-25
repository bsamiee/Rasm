internal import Algorithms
public import CoreGraphics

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
}

extension CGRect {
    public var isFiniteNonEmpty: Bool { !isEmpty && !isInfinite && minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite }

    public func flippedTopLeft(in container: CGRect) -> CGRect { CGRect(x: minX - container.minX, y: container.maxY - maxY, width: width, height: height) }

    public func pixelAligned(scale: CGFloat) -> CGRect {
        let alignedMinX = minX.pixelAligned(scale: scale)
        let alignedMinY = minY.pixelAligned(scale: scale)
        let alignedMaxX = maxX.pixelAligned(scale: scale)
        let alignedMaxY = maxY.pixelAligned(scale: scale)
        return CGRect(x: alignedMinX, y: alignedMinY, width: max(0, alignedMaxX - alignedMinX), height: max(0, alignedMaxY - alignedMinY))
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

    public func neighbor<ID>(toward direction: DisplayDirection, among frames: some Sequence<(id: ID, frame: CGRect)>, minimumTravel: Double = 0.5) -> ID? {
        let source = facing(direction)
        return frames.lazy.map { candidate in (id: candidate.id, frame: candidate.frame.facing(direction)) }.filter { candidate in candidate.frame.midX - source.midX > minimumTravel }.min {
            lhs, rhs in hypot(lhs.frame.midX - source.midX, lhs.frame.midY - source.midY) < hypot(rhs.frame.midX - source.midX, rhs.frame.midY - source.midY)
        }?.id
    }

    public func parked(beyond edge: DisplayDirection, of bounds: CGRect, peek: CGFloat, avoiding others: [CGRect] = []) -> CGRect {
        let place = { (side: DisplayDirection) -> CGRect in
            let (rect, limit) = (facing(side), bounds.facing(side))
            return CGRect(x: limit.maxX - peek, y: rect.minY, width: rect.width, height: rect.height).turned(side.outward.inverted())
        }
        let covered = { (rect: Self) -> Double in others.reduce(0) { area, other in area + (rect.overlapArea(with: other) ?? 0) } }
        return ([edge] + DisplayDirection.allCases).map(place).min { lhs, rhs in covered(lhs) < covered(rhs) } ?? place(edge)
    }

    func facing(_ direction: DisplayDirection) -> CGRect { turned(direction.outward) }

    fileprivate func turned(_ transform: CGAffineTransform) -> CGRect {
        let (near, far, extent) = (origin.applying(transform), CGPoint(x: maxX, y: maxY).applying(transform), size.applying(transform))
        return CGRect(x: min(near.x, far.x), y: min(near.y, far.y), width: abs(extent.width), height: abs(extent.height))
    }

    func overlap(_ other: CGRect, across direction: DisplayDirection) -> (shared: CGFloat, shorter: CGFloat) {
        let (lhs, rhs) = (facing(direction), other.facing(direction))
        return (min(lhs.maxY, rhs.maxY) - max(lhs.minY, rhs.minY), min(lhs.height, rhs.height))
    }

    func overlapArea(with other: CGRect) -> Double? {
        let shared = intersection(other)
        return shared.isNull ? nil : Double(shared.width * shared.height)
    }
}

extension Collection<Double> {
    func stacked(from origin: Double = 0, gap: Double = 0) -> [(start: Double, length: Double)] {
        zip(reductions(origin) { start, length in start + (length + gap) }, self).map { start, length in (start: start, length: length) }
    }
}

extension CGAffineTransform { public static var quartzToAppKit: Self { Self(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGDisplayBounds(CGMainDisplayID()).height) } }
