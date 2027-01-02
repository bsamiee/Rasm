public import CoreGraphics
internal import Darwin
private import Desktop
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct RubberBand: Hashable, Sendable {
    public static let standard = Self()

    public var resistance: Double = 0.075
    public var limit: Double? = nil

    public func offset(for overscroll: Double, dimension: Double) -> Double { response(to: overscroll, across: dimension).offset }

    public func inverseOffset(for visualOffset: Double, dimension: Double) -> Double {
        projected(visualOffset, across: dimension) { magnitude, remaining in
            let distance = resistance <= 1 ? magnitude / resistance / remaining : magnitude / (resistance * remaining)
            return copysign(min(distance, .greatestFiniteMagnitude), visualOffset)
        }
    }

    public func derivative(at overscroll: Double, dimension: Double) -> Double { response(to: overscroll, across: dimension).slope }

    public func derivative(atOffset visualOffset: Double, dimension: Double) -> Double { projected(visualOffset, across: dimension) { _, remaining in resistance * remaining * remaining } }

    public func clampedOffset(_ proposed: Double, within limits: ClosedRange<Double>, dimension: Double) -> Double { adjusted(proposed, within: limits, dimension: dimension, using: offset) }

    public func clampedPoint(_ proposed: CGPoint, within limits: CGRect, viewport: CGSize, vertical: Self? = nil) -> CGPoint {
        adjusted(proposed, within: limits, viewport: viewport, x: clampedOffset, y: (vertical ?? self).clampedOffset)
    }

    public func unclampedOffset(_ displayed: Double, within limits: ClosedRange<Double>, dimension: Double) -> Double {
        adjusted(displayed, within: limits, dimension: dimension, using: inverseOffset)
    }

    public func unclampedPoint(_ displayed: CGPoint, within limits: CGRect, viewport: CGSize, vertical: Self? = nil) -> CGPoint {
        adjusted(displayed, within: limits, viewport: viewport, x: unclampedOffset, y: (vertical ?? self).unclampedOffset)
    }

    private func adjusted(_ value: Double, within limits: ClosedRange<Double>, dimension: Double, using transform: (Double, Double) -> Double) -> Double {
        let boundary = min(max(value, limits.lowerBound), limits.upperBound)
        switch boundary {
        case _ where boundary.isFinite && value != boundary:
            let adjusted = boundary + transform(value - boundary, dimension)
            return adjusted.isInfinite ? copysign(.greatestFiniteMagnitude, adjusted) : adjusted
        default: return value
        }
    }

    private func adjusted(_ point: CGPoint, within limits: CGRect, viewport: CGSize, x: (Double, ClosedRange<Double>, Double) -> Double, y: (Double, ClosedRange<Double>, Double) -> Double) -> CGPoint
    {
        let lower = CGPoint(x: limits.minX, y: limits.minY)
        let upper = CGPoint(x: limits.maxX, y: limits.maxY)
        return !limits.isNull && !limits.isInfinite && lower.isFinite && upper.isFinite
            ? CGPoint(x: x(point.x, lower.x...upper.x, viewport.width), y: y(point.y, lower.y...upper.y, viewport.height)) : point
    }

    private func response(to overscroll: Double, across dimension: Double) -> (offset: Double, slope: Double) {
        switch reach(across: dimension) {
        case let reach? where !overscroll.isNaN:
            let distance = abs(overscroll)
            let scaled = resistance * distance
            let smaller = min(scaled, reach)
            let ratio = scaled.isFinite ? smaller / max(scaled, reach) : reach / distance / resistance
            let denominator = 1 + ratio
            let magnitude = smaller / denominator
            let remaining = (scaled <= reach ? 1 : ratio) / denominator
            return (copysign(min(magnitude, reach.nextDown), overscroll), resistance * remaining * remaining)
        default: return (0, 0)
        }
    }

    private func projected(_ offset: Double, across dimension: Double, using transform: (Double, Double) -> Double) -> Double {
        reach(across: dimension).map { reach in
            let magnitude = min(abs(offset), reach.nextDown)
            return offset.isNaN ? 0 : transform(magnitude, (reach - magnitude) / reach)
        } ?? 0
    }

    private func reach(across dimension: Double) -> Double? {
        let reach = limit ?? dimension
        return resistance.isFinite && resistance > 0 && reach.isFinite && reach > 0 ? reach : nil
    }
}
