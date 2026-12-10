public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MotionPolicy: Comparable, Hashable, CaseIterable, Sendable {
    case system
    case reduced
    case disabled
}

public enum MotionFallback: Hashable, CaseIterable, Sendable {
    case fade
    case cut
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MotionPolicy {
    public var permitsSpatialMotion: Bool { self == .system }

    public var permitsAmbientMotion: Bool { self == .system }

    public var permitsCrossfade: Bool { self != .disabled }

    public var permitsTracking: Bool { self != .disabled }

    public func permits(spatial: Bool) -> Bool {
        spatial ? permitsSpatialMotion : permitsCrossfade
    }

    public func effectivePolicy(for fallback: MotionFallback) -> MotionPolicy {
        switch (self, fallback) {
            case (.reduced, .cut), (.disabled, _): .disabled
            case (.system, _), (.reduced, .fade): self
        }
    }

    public func resolve(
        _ animation: Animation?,
        fallback: MotionFallback = .fade,
        isTracking: Bool = false,
        reducedAnimation: Animation = MotionScale.reducedCrossfade,
    ) -> Animation? {
        switch (self, isTracking, fallback) {
            case (.system, _, _): animation
            case (.reduced, true, _): nil
            case (.reduced, false, .fade): animation.map { _ in reducedAnimation }
            case (.reduced, false, .cut), (.disabled, _, _): nil
        }
    }

    public func apply(
        to transaction: inout Transaction,
        animation: Animation? = nil,
        fallback: MotionFallback = .fade,
        isTracking: Bool = false,
    ) {
        guard self != .disabled else {
            transaction.animation = nil
            transaction.disablesAnimations = true
            return
        }
        guard !transaction.disablesAnimations else { return }
        transaction.animation = resolve(animation ?? transaction.animation, fallback: fallback, isTracking: isTracking)
    }
}

extension EnvironmentValues {
    public var motionPolicy: MotionPolicy {
        let systemPolicy: MotionPolicy = accessibilityReduceMotion ? .reduced : .system
        return max(requestedMotionPolicy, systemPolicy)
    }

    @Entry fileprivate var requestedMotionPolicy: MotionPolicy = .system
}

extension View {
    public func motionPolicy(_ policy: MotionPolicy) -> some View {
        modifier(MotionPolicyScope())
            .transformEnvironment(\.requestedMotionPolicy) { inherited in
                inherited = max(inherited, policy)
            }
    }

    public func motionAnimation(
        _ animation: Animation?,
        value: some Equatable,
        fallback: MotionFallback = .fade,
        isTracking: Bool = false,
    ) -> some View {
        modifier(MotionAnimationModifier(animation: animation, value: value, fallback: fallback, isTracking: isTracking))
    }

    public func trackingMotionVelocity(_ enabled: Bool = true) -> some View {
        transaction { transaction in
            transaction.tracksVelocity = enabled
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MotionPolicyScope: ViewModifier {
    @Environment(\.motionPolicy) private var policy

    func body(content: Content) -> some View {
        content.transaction { transaction in
            guard policy != .system else { return }
            policy.apply(to: &transaction)
        }
    }
}

private struct MotionAnimationModifier<Value: Equatable>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    let animation: Animation?
    let value: Value
    let fallback: MotionFallback
    let isTracking: Bool

    func body(content: Content) -> some View {
        content.transaction(value: value) { transaction in
            policy.apply(to: &transaction, animation: animation, fallback: fallback, isTracking: isTracking)
        }
    }
}
