public import CoreGraphics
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
    public var reducedDuration: TimeInterval = 0.14
    public var panelOpenDuration: TimeInterval = 0.18
    public var panelCloseDuration: TimeInterval = 0.14
    public var scaleFadeFactor: CGFloat = 0.96
    public var slideFadeOffset: CGFloat = 16

    public func spring(for timing: Timing) -> Spring? {
        switch timing {
        case .micro: micro
        case .snappy: snappy
        case .smooth: smooth
        case .gentle: gentle
        case .bouncy: bouncy
        case .instant, .custom: nil
        }
    }

    public func animation(_ timing: Timing, policy: Policy = .system, fallback: Fallback = .fade) -> Animation? {
        let requested: Animation? =
            switch timing {
            case .custom(let animation): animation
            case .instant, .micro, .snappy, .smooth, .gentle, .bouncy: spring(for: timing).map { .spring($0) }
            }
        return switch policy.limited(by: fallback) {
        case .system: requested
        case .reduced: requested.map { _ in .timingCurve(decelerateCurve, duration: reducedDuration) }
        case .disabled: nil
        }
    }

    public func apply(_ timing: Timing? = nil, to transaction: inout Transaction, policy: Policy, fallback: Fallback = .fade) {
        var resolved = transaction
        resolved.animation = animation(timing ?? .custom(transaction.animation), policy: policy, fallback: fallback)
        resolved.disablesAnimations = policy.limited(by: fallback) == .disabled
        transaction = transaction.disablesAnimations ? transaction : resolved
    }

    public static func relativeVelocity(gestureVelocity: Double, from current: Double, to target: Double) -> Double {
        let relative = gestureVelocity / (target - current)
        return relative.isFinite ? relative : 0
    }
}

private struct MotionScope<Content: View>: View {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.configuredTheme.motion) private var motion

    let timing: Motion.Timing?
    let fallback: Motion.Fallback
    let content: (@escaping (inout Transaction) -> Void) -> Content

    var body: some View { content { [motion, policy] transaction in motion.apply(timing, to: &transaction, policy: policy, fallback: fallback) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry package var requestedMotionPolicy = Motion.Policy.system

    public var motionPolicy: Motion.Policy { max(requestedMotionPolicy, accessibilityReduceMotion || accessibilityPrefersCrossFadeTransitions ? .reduced : .system) }
}

extension View {
    public func motionPolicy(_ policy: Motion.Policy) -> some View {
        MotionScope(timing: nil, fallback: .fade) { apply in transaction(apply) }.transformEnvironment(\.requestedMotionPolicy) { inherited in inherited = max(inherited, policy) }
    }

    public func motionAnimation(_ timing: Motion.Timing, value: some Equatable, fallback: Motion.Fallback = .fade) -> some View {
        MotionScope(timing: timing, fallback: fallback) { apply in transaction(value: value, apply) }
    }

    public func motionAnimation<Content: View>(_ timing: Motion.Timing, fallback: Motion.Fallback = .cut, @ContentBuilder body: @escaping (PlaceholderContentView<Self>) -> Content) -> some View {
        MotionScope(timing: timing, fallback: fallback) { apply in transaction(apply, body: body) }
    }
}
