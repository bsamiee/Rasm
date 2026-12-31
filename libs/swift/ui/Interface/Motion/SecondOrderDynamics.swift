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

    public static let snappy = Self(spring: Spring(response: 1 / 3.4, dampingRatio: 0.92))
    public static let smooth = Self(spring: Spring(response: 1 / 2.2, dampingRatio: 1))
    public static let bouncy = Self(spring: Spring(response: 1 / 2.8, dampingRatio: 0.65), response: 0.5)

    private let spring: Spring
    private let targetResponse: Double
    public let restDistance: Double

    public init?(frequency: Double, damping: Double, response: Double = 0, restDistance: Double? = nil) {
        let angular = 2 * .pi * frequency
        let stiffness = angular * angular
        let drag = 2 * angular * damping
        switch (stiffness.positiveFinite, drag.nonnegativeFinite, restDistance ?? Self.smooth.restDistance) {
        case (let stiffness?, let drag?, let distance) where frequency > 0 && distance.positiveFinite != nil && (response * (drag / 2)).isFinite:
            self.init(spring: Spring(stiffness: stiffness, damping: drag, allowOverDamping: true), response: response, restDistance: distance)
        default: return nil
        }
    }

    private init(spring: Spring, response: Double = 0, restDistance: Double = 0.001 / 64) {
        self.spring = spring
        targetResponse = response * (spring.damping / 2)
        self.restDistance = restDistance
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

private struct DynamicsState<Value: VectorArithmetic>: AnimationStateKey { static var defaultValue: SecondOrderDynamics.State<Value> { .init() } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Animation { public static func secondOrder(_ dynamics: SecondOrderDynamics = .smooth) -> Self { Self(dynamics) } }
