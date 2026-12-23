internal import Desktop
public import Foundation
public import SwiftUI

// --- [VALUES] --------------------------------------------------------------------------

private let springRestEpsilon = 0.001 / 64

// --- [TYPES] ---------------------------------------------------------------------------

public struct SecondOrderDynamicsParameters: Hashable, Sendable {
    public static let snappy = Self(uncheckedFrequency: 3.4, damping: 0.92, response: 0)
    public static let smooth = Self(uncheckedFrequency: 2.2, damping: 1, response: 0)
    public static let bouncy = Self(uncheckedFrequency: 2.8, damping: 0.65, response: 0.5)

    public let frequency: Double
    public let damping: Double
    public let response: Double

    public init?(frequency: Double, damping: Double, response: Double = 0) {
        let angularFrequency = 2 * .pi * frequency
        let stiffness = angularFrequency * angularFrequency
        let drag = damping * (2 * angularFrequency)
        switch frequency {
        case 0... where frequency > 0 && stiffness.isFinite && stiffness > 0 && damping >= 0 && drag.isFinite && (response * drag).isFinite:
            self.init(uncheckedFrequency: frequency, damping: damping, response: response)
        default: return nil
        }
    }

    private init(uncheckedFrequency frequency: Double, damping: Double, response: Double) {
        self.frequency = frequency
        self.damping = damping
        self.response = response
    }
}

public struct SecondOrderDynamics: Hashable, Sendable {
    public struct State<Value: VectorArithmetic> {
        public let position: Value
        public let velocity: Value
        public let time: TimeInterval
        public let isAtRest: Bool
        fileprivate let previousTarget: Value
    }

    private let spring: Spring
    private let targetResponse: Double

    public init(parameters: SecondOrderDynamicsParameters) {
        let angularFrequency = 2 * .pi * parameters.frequency
        let drag = parameters.damping * (2 * angularFrequency)
        spring = Spring(stiffness: angularFrequency * angularFrequency, damping: drag, allowOverDamping: true)
        targetResponse = parameters.response * drag / 2
    }

    public func sample<Value: VectorArithmetic>(target: Value, at time: TimeInterval, from state: State<Value>) -> State<Value> {
        let elapsed = time - state.time
        return switch elapsed {
        case 0... where elapsed.isFinite && elapsed > 0:
            {
                let initialVelocity = state.velocity + (target - state.previousTarget).scaled(by: targetResponse)
                let (position, velocity) = spring.motionSample(from: state.position, to: target, velocity: initialVelocity, at: elapsed)
                let toleranceSquared = springRestEpsilon * springRestEpsilon
                let atRest = (target - position).magnitudeSquared < toleranceSquared && velocity.magnitudeSquared < toleranceSquared
                return State(position: atRest ? target : position, velocity: atRest ? .zero : velocity, time: time, isAtRest: atRest, previousTarget: target)
            }()
        default: state
        }
    }
}

extension SecondOrderDynamics.State {
    public init(position: Value = .zero, velocity: Value = .zero, at time: TimeInterval = 0, target: Value = .zero) {
        self.init(position: position, velocity: velocity, time: time.isFinite ? time : 0, isAtRest: false, previousTarget: target)
    }

    package var activeVelocity: Value? { isAtRest ? nil : velocity }
}

extension SecondOrderDynamics.State: Equatable where Value: Equatable {}
extension SecondOrderDynamics.State: Sendable where Value: Sendable {}

public struct BallisticSpring: Hashable, Sendable {
    public struct State<Value: VectorArithmetic> {
        public let position: Value
        public let velocity: Value
        public let isActive: Bool
        fileprivate let origin: Value
        fileprivate let launchVelocity: Value
        fileprivate let startedAt: TimeInterval
    }

    private let spring: Spring
    private let initialVelocity: Double
    private let initialVelocityScale: Double
    private let restEpsilon: Double

    public init(spring: Spring = .snappy, initialVelocity: Double = 0, initialVelocityScale: Double = 1, restEpsilon: Double? = nil) {
        self.spring = spring
        self.initialVelocity = initialVelocity.isFinite ? initialVelocity : 0
        self.initialVelocityScale = initialVelocityScale.isFinite ? initialVelocityScale : 1
        self.restEpsilon = restEpsilon.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? springRestEpsilon
    }

    public func sample<Value: VectorArithmetic>(target: Value, at time: TimeInterval, from state: State<Value>) -> State<Value> {
        let displacement = target - state.origin
        let launchVelocity = state.isActive || initialVelocity == 0 ? state.launchVelocity : displacement.scaled(by: initialVelocity)
        let elapsed = max(0, time - state.startedAt)
        let active = time.isFinite && elapsed < spring.settlingDuration(target: displacement, initialVelocity: launchVelocity, epsilon: restEpsilon)
        let (position, velocity) = active ? spring.motionSample(from: state.origin, to: target, velocity: launchVelocity, at: elapsed) : (target, .zero)
        return State(position: position, velocity: velocity, isActive: active, origin: state.origin, launchVelocity: launchVelocity, startedAt: state.startedAt)
    }

    public func handoff<Value: VectorArithmetic>(position: Value, velocity: Value?, at time: TimeInterval) -> State<Value>? {
        time.isFinite
            ? velocity.map { velocity in
                let scaled = velocity.scaled(by: initialVelocityScale)
                return State(position: position, velocity: scaled, isActive: true, origin: position, launchVelocity: scaled, startedAt: time)
            } : nil
    }
}

extension BallisticSpring.State {
    public init(position: Value = .zero, at time: TimeInterval = 0) {
        self.init(position: position, velocity: .zero, isActive: false, origin: position, launchVelocity: .zero, startedAt: time.isFinite ? time : 0)
    }
}

extension BallisticSpring.State: Equatable where Value: Equatable {}
extension BallisticSpring.State: Sendable where Value: Sendable {}

private enum SpringAnimation: CustomAnimation {
    case dynamics(SecondOrderDynamics)
    case ballistic(BallisticSpring)

    func animate<Value: VectorArithmetic>(value: Value, time: TimeInterval, context: inout AnimationContext<Value>) -> Value? {
        let sample = sample(target: value, at: time, from: context.state[MotionState<Value>.self])
        context.state[MotionState<Value>.self] = sample
        return sample.motion?.position
    }

    func velocity<Value: VectorArithmetic>(value: Value, time: TimeInterval, context: AnimationContext<Value>) -> Value? {
        sample(target: value, at: time, from: context.state[MotionState<Value>.self]).motion?.velocity
    }

    func shouldMerge<Value: VectorArithmetic>(previous: Animation, value: Value, time: TimeInterval, context: inout AnimationContext<Value>) -> Bool {
        var previousContext = context
        let previousVelocity = time.isFinite ? previous.velocity(value: value, time: time, context: previousContext) : nil
        let state: MotionState<Value>? = previousVelocity.flatMap { velocity in
            previous.animate(value: value, time: time, context: &previousContext).flatMap { position in
                switch self {
                case .dynamics: .dynamics(.init(position: position, velocity: velocity, at: time, target: value))
                case .ballistic(let spring): spring.handoff(position: position, velocity: velocity, at: time).map(MotionState.ballistic)
                }
            }
        }
        return state.map { context.state[MotionState<Value>.self] = $0 } != nil
    }

    private func sample<Value: VectorArithmetic>(target: Value, at time: TimeInterval, from state: MotionState<Value>?) -> MotionState<Value> {
        switch (self, state) {
        case (.dynamics(let system), .dynamics(let previous)): .dynamics(system.sample(target: target, at: time, from: previous))
        case (.dynamics(let system), _): .dynamics(system.sample(target: target, at: time, from: .init()))
        case (.ballistic(let spring), .ballistic(let previous)): .ballistic(spring.sample(target: target, at: time, from: previous))
        case (.ballistic(let spring), _): .ballistic(spring.sample(target: target, at: time, from: .init()))
        }
    }
}

private enum MotionState<Value: VectorArithmetic>: AnimationStateKey {
    case dynamics(SecondOrderDynamics.State<Value>)
    case ballistic(BallisticSpring.State<Value>)

    static var defaultValue: Self? { nil }

    var motion: (position: Value, velocity: Value)? {
        switch self {
        case .dynamics(let state): state.activeVelocity.map { (state.position, $0) }
        case .ballistic(let state): state.isActive ? (state.position, state.velocity) : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Animation {
    public static func secondOrderDynamics(_ parameters: SecondOrderDynamicsParameters = .smooth) -> Animation { Animation(SpringAnimation.dynamics(SecondOrderDynamics(parameters: parameters))) }

    public static func secondOrderDynamics(frequency: Double, damping: Double, response: Double = 0) -> Animation {
        .secondOrderDynamics(SecondOrderDynamicsParameters(frequency: frequency, damping: damping, response: response) ?? .smooth)
    }

    public static func ballisticSpring(_ spring: Spring = .snappy, initialVelocity: Double = 0, initialVelocityScale: Double = 1) -> Animation {
        Animation(SpringAnimation.ballistic(BallisticSpring(spring: spring, initialVelocity: initialVelocity, initialVelocityScale: initialVelocityScale)))
    }
}
