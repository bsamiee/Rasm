public import Desktop
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct StripDynamicsPolicy: Hashable, Sendable {
    public var response: Double = 0.35
    public var dampingRatio: Double = 1
    public var settlingThreshold: Double = 0.25
    public var decelerationRate: Double = DecelerationCurve.defaultRate
    public var velocity: VelocityEstimation = VelocityEstimation.window()
    public var rubberBand: RubberBand = RubberBand(resistance: 0.55, limit: 120)

    public var spring: Spring {
        let standard = Self()
        return Spring(response: response.positiveFinite ?? standard.response, dampingRatio: dampingRatio.positiveFinite ?? standard.dampingRatio)
    }

    public var deceleration: DecelerationCurve { DecelerationCurve(rate: decelerationRate) }

    public func settling<ID: Hashable & Sendable>(
        _ workspace: StripWorkspace<ID>, velocity: Double, alignment: StripWorkspace<ID>.Alignment = .leading, reusing solved: StripWorkspace<ID>.Geometry? = nil
    ) -> StripWorkspace<ID> {
        let resting = workspace.viewport.offset + deceleration.restingDisplacement(velocity.isFinite ? velocity : 0)
        return workspace.settling(at: resting, velocity: velocity, alignment: alignment, reusing: solved)
    }

    public func settlingDuration(from start: Double, to end: Double, velocity: Double) -> Double {
        spring.settlingDuration(fromValue: start, toValue: end, initialVelocity: velocity.isFinite ? velocity : 0, epsilon: settlingThreshold.positiveFinite ?? Self().settlingThreshold)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Spring {
    public func motionSample<Value: VectorArithmetic>(from position: Value, to target: Value, velocity initialVelocity: Value, at time: TimeInterval) -> (position: Value, velocity: Value) {
        switch time {
        case .infinity: return (target, .zero)
        case _ where !(time > 0): return (position, initialVelocity)
        default: return sample(from: position, to: target, velocity: initialVelocity, at: time)
        }
    }

    private func sample<Value: VectorArithmetic>(from position: Value, to target: Value, velocity initialVelocity: Value, at time: TimeInterval) -> (position: Value, velocity: Value) {
        let displacement = target - position
        var offset = Value.zero
        var change = initialVelocity
        switch dampingRatio {
        case ...1: update(value: &offset, velocity: &change, target: displacement, deltaTime: time)
        case let ratio:
            let drag = damping / mass
            let frequency = drag / ratio / 2
            let acceleration = displacement.scaled(by: frequency * frequency) - initialVelocity.scaled(by: drag)
            offset = value(target: displacement, initialVelocity: initialVelocity, time: time)
            change = initialVelocity + value(target: .zero - initialVelocity, initialVelocity: acceleration, time: time)
        }
        return (offset == displacement ? target : position + offset, change)
    }
}
