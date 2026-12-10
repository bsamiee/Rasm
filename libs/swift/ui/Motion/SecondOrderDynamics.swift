public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct SecondOrderDynamicsParameters: Hashable, Sendable {
    public static let snappy = Self(uncheckedFrequency: 3.4, damping: 0.92, response: 0.0)
    public static let smooth = Self(uncheckedFrequency: 2.2, damping: 1.0, response: 0.0)
    public static let bouncy = Self(uncheckedFrequency: 2.8, damping: 0.65, response: 0.5)

    public let frequency: Double
    public let damping: Double
    public let response: Double

    public init?(frequency: Double, damping: Double, response: Double = 0.0) {
        guard frequency.isFinite, frequency > 0, damping.isFinite, damping >= 0, response.isFinite else {
            return nil
        }
        self.frequency = frequency
        self.damping = damping
        self.response = response
    }

    private init(uncheckedFrequency frequency: Double, damping: Double, response: Double) {
        self.frequency = frequency
        self.damping = damping
        self.response = response
    }

    public var k1: Double {
        damping / (.pi * frequency)
    }

    public var k2: Double {
        let omega = 2 * .pi * frequency
        return 1 / (omega * omega)
    }

    public var k3: Double {
        response * damping / (2 * .pi * frequency)
    }

    public func k2Stable(for deltaTime: TimeInterval) -> Double {
        let dt = deltaTime.isFinite && deltaTime > 0 ? deltaTime : 0
        return max(k2, dt * dt / 2 + dt * k1 / 2, dt * k1)
    }
}

public struct SecondOrderDynamicsSystem<Value: VectorArithmetic> {
    public static var unitScale: Double { 64.0 }
    public static var settleToleranceSquared: Double { 1e-6 }
    private static var integrationMaxStep: TimeInterval { 1.0 / 240.0 }
    private static var maxSubstepCount: Int { 4_096 }

    public struct State {
        public var position: Value
        public var velocity: Value
        public var lastTime: TimeInterval
        public var previousTarget: Value
        public var isSettled: Bool

        public init(
            position: Value = .zero,
            velocity: Value = .zero,
            lastTime: TimeInterval = 0,
            previousTarget: Value = .zero,
            isSettled: Bool = false,
        ) {
            self.position = position
            self.velocity = velocity
            self.lastTime = lastTime
            self.previousTarget = previousTarget
            self.isSettled = isSettled
        }
    }

    public let parameters: SecondOrderDynamicsParameters

    public init(parameters: SecondOrderDynamicsParameters) {
        self.parameters = parameters
    }

    public func step(state: inout State, target: Value, deltaTime: TimeInterval) {
        guard deltaTime.isFinite, deltaTime > 0 else { return }
        let steps = min(Self.maxSubstepCount, max(1, Int((deltaTime / Self.integrationMaxStep).rounded(.up))))
        let dt = deltaTime / Double(steps)
        let k1 = parameters.k1
        let k2Stable = parameters.k2Stable(for: dt)
        let k3 = parameters.k3

        for _ in 0..<steps {
            let targetRate = (target - state.previousTarget).scaled(by: 1.0 / dt)
            state.position += state.velocity.scaled(by: dt)
            let residual = target + targetRate.scaled(by: k3) - state.position - state.velocity.scaled(by: k1)
            state.velocity += residual.scaled(by: dt / k2Stable)
            state.previousTarget = target
        }

        state.lastTime += deltaTime
        let scaledDisplacement = (target - state.position).scaled(by: Self.unitScale)
        let scaledVelocity = state.velocity.scaled(by: Self.unitScale)
        state.isSettled =
            scaledDisplacement.magnitudeSquared < Self.settleToleranceSquared
            && scaledVelocity.magnitudeSquared < Self.settleToleranceSquared
    }

    public func evaluate(value: Value, time: TimeInterval, state: inout State) -> Value? {
        let elapsed = time.isFinite ? max(0, time - state.lastTime) : 0
        step(state: &state, target: value, deltaTime: elapsed)
        guard !state.isSettled else {
            state.position = value
            state.velocity = .zero
            return nil
        }
        return state.position
    }

    public func merge(state: inout State) -> Bool {
        guard !state.isSettled else { return false }
        state.lastTime = 0
        return true
    }
}

extension SecondOrderDynamicsSystem: Equatable where Value: Equatable {}
extension SecondOrderDynamicsSystem: Sendable where Value: Sendable {}
extension SecondOrderDynamicsSystem.State: Equatable where Value: Equatable {}
extension SecondOrderDynamicsSystem.State: Sendable where Value: Sendable {}

public struct SecondOrderDynamicsAnimation: CustomAnimation, Hashable, Sendable {
    public let parameters: SecondOrderDynamicsParameters

    public init(parameters: SecondOrderDynamicsParameters = .smooth) {
        self.parameters = parameters
    }

    public nonisolated func animate<V: VectorArithmetic>(
        value: V,
        time: TimeInterval,
        context: inout AnimationContext<V>,
    ) -> V? {
        var state = context.state[DynamicsStateKey<V>.self] ?? SecondOrderDynamicsSystem<V>.State()
        let result = SecondOrderDynamicsSystem<V>(parameters: parameters).evaluate(value: value, time: time, state: &state)
        context.state[DynamicsStateKey<V>.self] = state
        return result
    }

    public nonisolated func velocity<V: VectorArithmetic>(
        value: V,
        time: TimeInterval,
        context: AnimationContext<V>,
    ) -> V? {
        var state = context.state[DynamicsStateKey<V>.self] ?? SecondOrderDynamicsSystem<V>.State()
        _ = SecondOrderDynamicsSystem<V>(parameters: parameters).evaluate(value: value, time: time, state: &state)
        return state.isSettled ? nil : state.velocity
    }

    public nonisolated func shouldMerge<V: VectorArithmetic>(
        previous _: Animation,
        value _: V,
        time _: TimeInterval,
        context: inout AnimationContext<V>,
    ) -> Bool {
        guard var state = context.state[DynamicsStateKey<V>.self],
            SecondOrderDynamicsSystem<V>(parameters: parameters).merge(state: &state)
        else { return false }
        context.state[DynamicsStateKey<V>.self] = state
        return true
    }
}

public struct BallisticSpringAnimation: CustomAnimation, Hashable, Sendable {
    public struct State<V: VectorArithmetic> {
        public var initialVelocity: V
        public var lastVelocity: V
        public var isActive: Bool

        public init(initialVelocity: V = .zero, lastVelocity: V = .zero, isActive: Bool = false) {
            self.initialVelocity = initialVelocity
            self.lastVelocity = lastVelocity
            self.isActive = isActive
        }
    }

    public static let defaultSettleEpsilon: Double = 0.001 / 64.0

    public let spring: Spring
    public let initialVelocityScale: Double
    public let settleEpsilon: Double

    public init(
        spring: Spring = .snappy,
        initialVelocityScale: Double = 1.0,
        settleEpsilon: Double = defaultSettleEpsilon,
    ) {
        self.spring = spring
        self.initialVelocityScale = initialVelocityScale.isFinite ? initialVelocityScale : 1.0
        self.settleEpsilon = settleEpsilon.isFinite && settleEpsilon > 0 ? settleEpsilon : Self.defaultSettleEpsilon
    }

    public nonisolated func evaluate<V: VectorArithmetic>(
        value: V,
        time: TimeInterval,
        state: inout State<V>,
    ) -> V? {
        let duration = spring.settlingDuration(target: value, initialVelocity: state.initialVelocity, epsilon: settleEpsilon)
        guard time.isFinite, time < duration else {
            state.lastVelocity = .zero
            state.isActive = false
            return nil
        }
        let position = spring.value(target: value, initialVelocity: state.initialVelocity, time: time)
        let currentVelocity = spring.velocity(target: value, initialVelocity: state.initialVelocity, time: time)
        state.lastVelocity = currentVelocity
        state.isActive = true
        return position
    }

    public nonisolated func handoff<V: VectorArithmetic>(
        previousVelocity: V?,
        state: inout State<V>,
    ) -> Bool {
        guard let velocity = previousVelocity ?? (state.isActive ? state.lastVelocity : nil) else {
            return false
        }
        state = State(
            initialVelocity: velocity.scaled(by: initialVelocityScale),
            lastVelocity: velocity,
            isActive: true,
        )
        return true
    }

    public nonisolated func animate<V: VectorArithmetic>(
        value: V,
        time: TimeInterval,
        context: inout AnimationContext<V>,
    ) -> V? {
        var state = context.state[BallisticStateKey<V>.self]
        let position = evaluate(value: value, time: time, state: &state)
        context.state[BallisticStateKey<V>.self] = state
        return position
    }

    public nonisolated func velocity<V: VectorArithmetic>(
        value: V,
        time: TimeInterval,
        context: AnimationContext<V>,
    ) -> V? {
        let initialVelocity = context.state[BallisticStateKey<V>.self].initialVelocity
        let duration = spring.settlingDuration(target: value, initialVelocity: initialVelocity, epsilon: settleEpsilon)
        guard time.isFinite, time < duration else { return nil }
        return spring.velocity(target: value, initialVelocity: initialVelocity, time: time)
    }

    public nonisolated func shouldMerge<V: VectorArithmetic>(
        previous: Animation,
        value: V,
        time: TimeInterval,
        context: inout AnimationContext<V>,
    ) -> Bool {
        var state = context.state[BallisticStateKey<V>.self]
        let previousVelocity = previous.velocity(value: value, time: time, context: context)
        guard handoff(previousVelocity: previousVelocity, state: &state) else { return false }
        context.state[BallisticStateKey<V>.self] = state
        return true
    }
}

private struct DynamicsStateKey<V: VectorArithmetic>: AnimationStateKey {
    static var defaultValue: SecondOrderDynamicsSystem<V>.State? { nil }
}

extension BallisticSpringAnimation.State: Equatable where V: Equatable {}
extension BallisticSpringAnimation.State: Sendable where V: Sendable {}

private struct BallisticStateKey<V: VectorArithmetic>: AnimationStateKey {
    static var defaultValue: BallisticSpringAnimation.State<V> {
        BallisticSpringAnimation.State()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Animation {
    public static func secondOrderDynamics(
        _ parameters: SecondOrderDynamicsParameters = .smooth
    ) -> Animation {
        Animation(SecondOrderDynamicsAnimation(parameters: parameters))
    }

    public static func secondOrderDynamics(
        frequency: Double,
        damping: Double,
        response: Double = 0.0,
    ) -> Animation {
        let resolved = SecondOrderDynamicsParameters(frequency: frequency, damping: damping, response: response) ?? .smooth
        return Animation(SecondOrderDynamicsAnimation(parameters: resolved))
    }

    public static func ballisticSpring(
        _ spring: Spring = .snappy,
        initialVelocityScale: Double = 1.0,
    ) -> Animation {
        Animation(BallisticSpringAnimation(spring: spring, initialVelocityScale: initialVelocityScale))
    }
}
