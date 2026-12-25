public import CoreGraphics
internal import Desktop
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RubberBand: Hashable, Sendable {
    public static let standard = Self()

    public var resistance: Double = 0.075

    public func offset(for overscroll: Double, dimension: Double) -> Double {
        dimension > 0 ? copysign(min(dimension.nextDown, 1 / (1 / (resistance * abs(overscroll)) + 1 / dimension)), overscroll) : 0
    }

    public func inverseOffset(for visualOffset: Double, dimension: Double) -> Double {
        let magnitude = min(abs(visualOffset), dimension.nextDown)
        return dimension > 0 ? copysign(min(magnitude / resistance / (1 - magnitude / dimension), .greatestFiniteMagnitude), visualOffset) : 0
    }

    public func derivative(at overscroll: Double, dimension: Double) -> Double {
        let stretch = 1 + resistance * abs(overscroll) / dimension
        return dimension > 0 ? resistance / stretch / stretch : 0
    }

    public func clampedOffset(_ proposed: Double, within limits: ClosedRange<Double>, dimension: Double) -> Double {
        let boundary = min(max(proposed, limits.lowerBound), limits.upperBound)
        return boundary + offset(for: proposed - boundary, dimension: dimension)
    }

    public func clampedPoint(_ proposed: CGPoint, within limits: CGRect, viewport: CGSize) -> CGPoint {
        CGPoint(x: clampedOffset(proposed.x, within: limits.minX...limits.maxX, dimension: viewport.width), y: clampedOffset(proposed.y, within: limits.minY...limits.maxY, dimension: viewport.height))
    }
}
