internal import Desktop
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SecondOrderDynamics: Hashable, Sendable {
    public struct State<Value: VectorArithmetic> {
        public let position: Value
        public let velocity: Value
        public let time: TimeInterval
        public let isAtRest: Bool
        fileprivate let previousTarget: Value
    }

    public static let snappy = Self(angularFrequency: 2 * .pi * 3.4, damping: 0.92, response: 0)
    public static let smooth = Self(angularFrequency: 2 * .pi * 2.2, damping: 1, response: 0)
    public static let bouncy = Self(angularFrequency: 2 * .pi * 2.8, damping: 0.65, response: 0.5)

    private let spring: Spring
    private let targetResponse: Double
    public let restDistance: Double

    public init?(frequency: Double, damping: Double, response: Double = 0, restDistance: Double? = nil) {
        let dynamics = Self(angularFrequency: 2 * .pi * frequency, damping: damping, response: response, restDistance: restDistance)
        let coefficients = [dynamics.spring.stiffness, dynamics.spring.damping, dynamics.targetResponse]
        switch damping {
        case 0... where frequency > 0 && dynamics.spring.stiffness > 0 && dynamics.restDistance.positiveFinite != nil && coefficients.allSatisfy(\.isFinite): self = dynamics
        default: return nil
        }
    }

    private init(angularFrequency: Double, damping: Double, response: Double, restDistance: Double? = nil) {
        spring = Spring(stiffness: angularFrequency * angularFrequency, damping: 2 * angularFrequency * damping, allowOverDamping: true)
        targetResponse = response * angularFrequency * damping
        self.restDistance = restDistance ?? 0.001 / 64
    }

    public func sample<Value: VectorArithmetic>(target: Value, at time: TimeInterval, from state: State<Value>) -> State<Value> {
        switch time - state.time {
        case let elapsed where elapsed.isFinite && elapsed > 0:
            let launchVelocity = state.velocity + (target - state.previousTarget).scaled(by: targetResponse)
            let (position, velocity) = spring.motionSample(from: state.position, to: target, velocity: launchVelocity, at: elapsed)
            let settled = max((target - position).magnitudeSquared, velocity.magnitudeSquared) < restDistance * restDistance
            return State(position: settled ? target : position, velocity: settled ? .zero : velocity, time: time, isAtRest: settled, previousTarget: target)
        default: return state
        }
    }
}

extension SecondOrderDynamics.State {
    public init(position: Value = .zero, velocity: Value = .zero, at time: TimeInterval = 0, target: Value = .zero) {
        self.init(position: position, velocity: velocity, time: time, isAtRest: false, previousTarget: target)
    }
}

extension SecondOrderDynamics.State: Equatable where Value: Equatable {}
extension SecondOrderDynamics.State: Sendable where Value: Sendable {}

private struct DynamicsState<Value: VectorArithmetic>: AnimationStateKey { static var defaultValue: SecondOrderDynamics.State<Value> { .init() } }

extension SecondOrderDynamics: CustomAnimation {
    public func animate<Value: VectorArithmetic>(value: Value, time: TimeInterval, context: inout AnimationContext<Value>) -> Value? {
        let state = sample(target: value, at: time, from: context.state[DynamicsState<Value>.self])
        context.state[DynamicsState<Value>.self] = state
        return state.isAtRest ? nil : state.position
    }

    public func velocity<Value: VectorArithmetic>(value: Value, time: TimeInterval, context: AnimationContext<Value>) -> Value? {
        let state = sample(target: value, at: time, from: context.state[DynamicsState<Value>.self])
        return state.isAtRest ? nil : state.velocity
    }

    public func shouldMerge<Value: VectorArithmetic>(previous: Animation, value: Value, time: TimeInterval, context: inout AnimationContext<Value>) -> Bool {
        var running = context
        let continued = previous.velocity(value: value, time: time, context: running).flatMap { velocity in
            previous.animate(value: value, time: time, context: &running).map { position in State(position: position, velocity: velocity, at: time, target: value) }
        }
        context.state[DynamicsState<Value>.self] = continued ?? context.state[DynamicsState<Value>.self]
        return continued != nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Animation { public static func secondOrder(_ dynamics: SecondOrderDynamics = .smooth) -> Self { Self(dynamics) } }
