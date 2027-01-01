internal import Encoding
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct StripDynamicsPolicy: Hashable, Sendable {
    public var response: Double = 0.35
    public var dampingRatio: Double = 1
    public var settlingThreshold: Double = 0.25
    public var decelerationRate: Double = DecelerationCurve.defaultRate
    public var velocity: VelocityEstimator.Method = VelocityEstimator.Method.window()
    public var rubberBand: RubberBand = RubberBand(resistance: 0.55, limit: 120)

    public var spring: Spring {
        Spring(response: response.isFinite && response > 0 ? response : Self().response, dampingRatio: dampingRatio.isFinite && dampingRatio > 0 ? dampingRatio : Self().dampingRatio)
    }
    public var deceleration: DecelerationCurve { DecelerationCurve(rate: decelerationRate) }

    public func settlingDuration(from start: Double, to end: Double, velocity: Double) -> Double {
        let epsilon = settlingThreshold.isFinite && settlingThreshold > 0 ? settlingThreshold : Self().settlingThreshold
        return spring.settlingDuration(fromValue: start, toValue: end, initialVelocity: velocity.isFinite ? velocity : 0, epsilon: epsilon)
    }
}
