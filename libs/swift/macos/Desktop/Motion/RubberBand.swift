public import CoreGraphics
internal import Darwin
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct RubberBand: Hashable, Sendable {
    public static let standard = Self()

    public var resistance: Double = 0.075
    public var limit: Double? = nil

    public func offset(for overscroll: Double, dimension: Double) -> Double {
        reach(across: dimension).flatMap { reach in
            overscroll == 0 || overscroll.isNaN ? nil : copysign(min(reach.nextDown, 1 / (1 / (resistance * abs(overscroll)) + 1 / reach)), overscroll)
        } ?? 0
    }

    public func inverseOffset(for visualOffset: Double, dimension: Double) -> Double {
        reach(across: dimension).flatMap { reach in
            let magnitude = min(abs(visualOffset), reach.nextDown)
            return visualOffset == 0 || visualOffset.isNaN ? nil : copysign(min(magnitude / resistance / (1 - magnitude / reach), .greatestFiniteMagnitude), visualOffset)
        } ?? 0
    }

    public func derivative(at overscroll: Double, dimension: Double) -> Double {
        reach(across: dimension).flatMap { reach in
            let stretch = 1 + resistance * abs(overscroll) / reach
            return overscroll.isNaN ? nil : resistance / stretch / stretch
        } ?? 0
    }

    public func clampedOffset(_ proposed: Double, within limits: ClosedRange<Double>, dimension: Double) -> Double {
        let boundary = min(max(proposed, limits.lowerBound), limits.upperBound)
        return boundary + offset(for: proposed - boundary, dimension: dimension)
    }

    public func clampedPoint(_ proposed: CGPoint, within limits: CGRect, viewport: CGSize) -> CGPoint {
        CGPoint(x: clampedOffset(proposed.x, within: limits.minX...limits.maxX, dimension: viewport.width), y: clampedOffset(proposed.y, within: limits.minY...limits.maxY, dimension: viewport.height))
    }

    private func reach(across dimension: Double) -> Double? {
        let reach = limit ?? dimension
        return resistance.isFinite && resistance > 0 && reach.isFinite && reach > 0 ? reach : nil
    }
}
