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

    public var spring: Spring { Spring(response: max(0.01, response), dampingRatio: max(0.05, dampingRatio)) }

    public func settlingDuration(from start: Double, to end: Double, velocity: Double) -> Double {
        spring.settlingDuration(fromValue: start, toValue: end, initialVelocity: velocity, epsilon: max(1e-4, settlingThreshold))
    }

    public var deceleration: DecelerationCurve { DecelerationCurve(rate: decelerationRate) }
}
