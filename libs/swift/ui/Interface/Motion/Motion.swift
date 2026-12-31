public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Motion: Hashable, Sendable {
    public enum Timing: Hashable, Sendable {
        case instant
        case micro
        case snappy
        case smooth
        case gentle
        case bouncy
        case custom(Animation?)
    }

    public enum Policy: Comparable, Hashable, CaseIterable, Sendable {
        case system
        case reduced
        case disabled

        public init(reducesMotion: Bool) { self = reducesMotion ? .reduced : .system }

        public var permitsMotion: Bool { self == .system }

        public var permitsCrossfade: Bool { self != .disabled }

        public func limited(by fallback: Fallback) -> Self {
            switch (self, fallback) {
            case (.reduced, .cut): .disabled
            case (.system, _), (.reduced, .fade), (.disabled, _): self
            }
        }
    }

    public enum Fallback: Hashable, CaseIterable, Sendable {
        case fade
        case cut
    }

    public var micro: Spring = .init(duration: 0.16, bounce: 0)
    public var snappy: Spring = .snappy(duration: 0.26)
    public var smooth: Spring = .smooth(duration: 0.36)
    public var gentle: Spring = .smooth(duration: 0.52)
    public var bouncy: Spring = .bouncy(duration: 0.42)
    public var standardCurve: UnitCurve = .easeInOut
    public var accelerateCurve: UnitCurve = .easeIn
    public var decelerateCurve: UnitCurve = .easeOut
    public var sharpCurve: UnitCurve = .bezier(startControlPoint: UnitPoint(x: 0.4, y: 0), endControlPoint: UnitPoint(x: 0.2, y: 1))
    public var follow: Animation = .interactiveSpring(duration: 0.3)
    public var release: Animation = .spring(duration: 0.6, bounce: 0.35)
    public var reducedDuration: TimeInterval = 0.14
    public var panelOpenDuration: TimeInterval = 0.18
    public var panelCloseDuration: TimeInterval = 0.14
    public var panelResize: Timing = .snappy
    public var scaleFadeFactor: CGFloat = 0.96
    public var slideFadeOffset: CGFloat = 16

    public func animation(_ timing: Timing, policy: Policy = .system, fallback: Fallback = .fade) -> Animation? {
        let requested: Animation? =
            switch timing {
            case .instant: nil
            case .micro: .spring(micro)
            case .snappy: .spring(snappy)
            case .smooth: .spring(smooth)
            case .gentle: .spring(gentle)
            case .bouncy: .spring(bouncy)
            case .custom(let animation): animation
            }
        return switch policy.limited(by: fallback) {
        case .system: requested
        case .reduced: requested.map { _ in .timingCurve(decelerateCurve, duration: reducedDuration) }
        case .disabled: nil
        }
    }

    public func apply(_ timing: Timing? = nil, to transaction: inout Transaction, policy: Policy, fallback: Fallback = .fade) {
        let limited = policy.limited(by: fallback)
        let isLocked = transaction.disablesAnimations
        transaction.animation = isLocked ? transaction.animation : animation(timing ?? .custom(transaction.animation), policy: limited)
        transaction.disablesAnimations = isLocked || limited == .disabled
    }

    public static func relativeVelocity(gestureVelocity: Double, from current: Double, to target: Double) -> Double {
        let relative = gestureVelocity / (target - current)
        return relative.isFinite ? relative : 0
    }
}

private struct PolicyAnimation: CustomAnimation {
    let timing: Motion.Timing
    let fallback: Motion.Fallback

    private func permitted(in environment: EnvironmentValues) -> Animation? { environment.configuredTheme.motion.animation(timing, policy: environment.motionPolicy, fallback: fallback) }

    func animate<Value: VectorArithmetic>(value: Value, time: TimeInterval, context: inout AnimationContext<Value>) -> Value? {
        permitted(in: context.environment)?.animate(value: value, time: time, context: &context)
    }

    func velocity<Value: VectorArithmetic>(value: Value, time: TimeInterval, context: AnimationContext<Value>) -> Value? {
        permitted(in: context.environment)?.velocity(value: value, time: time, context: context)
    }

    func shouldMerge<Value: VectorArithmetic>(previous: Animation, value: Value, time: TimeInterval, context: inout AnimationContext<Value>) -> Bool {
        let running = (previous.base as? Self).map { $0.permitted(in: context.environment) } ?? previous
        return running.flatMap { running in permitted(in: context.environment)?.shouldMerge(previous: running, value: value, time: time, context: &context) } ?? false
    }
}

private struct MotionReader<Content: View>: View {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.configuredTheme.motion) private var motion

    @ContentBuilder let content: (Motion, Motion.Policy) -> Content

    var body: some View { content(motion, policy) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry package var requestedMotionPolicy = Motion.Policy.system

    public var motionPolicy: Motion.Policy { max(requestedMotionPolicy, Motion.Policy(reducesMotion: accessibilityReduceMotion || accessibilityPrefersCrossFadeTransitions)) }

    var motionLimit: Motion.Policy {
        get { motionPolicy }
        set { requestedMotionPolicy = max(requestedMotionPolicy, newValue) }
    }
}

extension Animation { public static func motion(_ timing: Motion.Timing, fallback: Motion.Fallback = .cut) -> Self { Self(PolicyAnimation(timing: timing, fallback: fallback)) } }

extension View {
    public func motionPolicy(_ policy: Motion.Policy) -> some View {
        MotionReader { _, policy in
            transaction { transaction in
                transaction.animation = policy == .system || transaction.disablesAnimations ? transaction.animation : nil
                transaction.disablesAnimations = transaction.disablesAnimations || policy == .disabled
            }
        }.transformEnvironment(\.motionLimit) { inherited in inherited = policy }
    }

    public func motionAnimation(_ timing: Motion.Timing, value: some Equatable, fallback: Motion.Fallback = .cut) -> some View {
        MotionReader { motion, policy in transaction(value: value) { motion.apply(timing, to: &$0, policy: policy, fallback: fallback) } }
    }

    public func motionAnimation<Content: View>(_ timing: Motion.Timing, fallback: Motion.Fallback = .cut, @ContentBuilder body: @escaping (PlaceholderContentView<Self>) -> Content) -> some View {
        MotionReader { motion, policy in transaction({ motion.apply(timing, to: &$0, policy: policy, fallback: fallback) }, body: body) }
    }

    public func motionContentTransition(_ transition: ContentTransition, value: some Equatable, animation: Motion.Timing = .micro, fallback: Motion.Fallback = .fade) -> some View {
        MotionReader { _, policy in
            let permitted: ContentTransition =
                switch policy.limited(by: fallback) {
                case .system: transition
                case .reduced: .opacity
                case .disabled: .identity
                }
            contentTransition(permitted)
        }.motionAnimation(animation, value: value, fallback: fallback)
    }

    public func motionGlassTransition(_ transition: GlassEffectTransition = .materialize, fallback: Motion.Fallback = .fade) -> some View {
        MotionReader { _, policy in
            let permitted: GlassEffectTransition =
                switch policy.limited(by: fallback) {
                case .system: transition
                case .reduced: .materialize
                case .disabled: .identity
                }
            glassEffectTransition(permitted)
        }
    }

    public func motionScrollTransition(
        _ configuration: ScrollTransitionConfiguration = .interactive, axis: Axis? = nil, fallback: Motion.Fallback = .fade,
        transition: @escaping @Sendable (EmptyVisualEffect, ScrollTransitionPhase) -> some VisualEffect
    ) -> some View {
        MotionReader { _, policy in
            let permitted = policy.limited(by: fallback)
            scrollTransition(permitted == .system ? configuration : .identity, axis: axis, transition: transition).scrollTransition(permitted == .reduced ? .interactive : .identity, axis: axis) {
                effect, phase in effect.opacity(1 - abs(phase.value))
            }
        }
    }
}
