public import CoreGraphics
public import Foundation
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MotionPolicy: Comparable, Hashable, CaseIterable, Sendable {
    // --- [POLICIES]

    case system
    case reduced
    case disabled

    // --- [PERMISSIONS]

    public var permitsSpatialMotion: Bool { self == .system }

    public var permitsAmbientMotion: Bool { self == .system }

    public var permitsCrossfade: Bool { self != .disabled }

    public var permitsTracking: Bool { self != .disabled }

    public func permits(spatial: Bool) -> Bool {
        spatial ? permitsSpatialMotion : permitsCrossfade
    }

    // --- [RESOLUTION]

    public func effectivePolicy(for fallback: MotionFallback) -> Self {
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
        switch (effectivePolicy(for: fallback), isTracking) {
            case (.system, _): animation
            case (.reduced, false): animation.map { _ in reducedAnimation }
            case (.reduced, true), (.disabled, _): nil
        }
    }

    public func apply(
        to transaction: inout Transaction,
        animation: Animation? = nil,
        fallback: MotionFallback = .fade,
        isTracking: Bool = false,
        reducedAnimation: Animation = MotionScale.reducedCrossfade,
    ) {
        guard !transaction.disablesAnimations else { return }
        let resolved = resolve(
            animation ?? transaction.animation,
            fallback: fallback,
            isTracking: isTracking,
            reducedAnimation: reducedAnimation,
        )
        if transaction.animation != resolved {
            transaction.animation = resolved
        }
        if self == .disabled {
            transaction.disablesAnimations = true
        }
    }
}

public enum MotionFallback: Hashable, CaseIterable, Sendable {
    case fade
    case cut
}

public enum RenderActivity: Hashable, Sendable {
    case active
    case throttled(hz: Int)
    case paused

    public var isPaused: Bool { self == .paused }

    public var effectiveHz: Int? {
        switch self {
            case .active: nil
            case .throttled(let hz): max(1, hz)
            case .paused: 0
        }
    }

    public var frameInterval: TimeInterval? {
        effectiveHz.flatMap { hz in hz > 0 ? 1.0 / Double(hz) : nil }
    }

    public func merged(with other: Self) -> Self {
        switch (self, other) {
            case (.paused, _), (_, .paused): .paused
            case (.throttled(let lhs), .throttled(let rhs)): .throttled(hz: max(1, min(lhs, rhs)))
            case (.throttled(let hz), .active), (.active, .throttled(let hz)): .throttled(hz: max(1, hz))
            case (.active, .active): .active
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SurfaceInteraction: Equatable, Sendable {
    public enum Phase: Hashable, CaseIterable, Sendable {
        case idle
        case hovered
        case pressed
        case dragging
    }

    public static let idle = Self()

    public let phase: Phase
    public let normalizedLocation: CGPoint
    public let velocity: CGVector

    public init(
        phase: Phase = .idle,
        normalizedLocation: CGPoint = CGPoint(x: 0.5, y: 0.5),
        velocity: CGVector = .zero,
    ) {
        self.phase = phase
        self.normalizedLocation = CGPoint(
            x: normalizedLocation.x.isFinite ? min(max(normalizedLocation.x, 0), 1) : 0.5,
            y: normalizedLocation.y.isFinite ? min(max(normalizedLocation.y, 0), 1) : 0.5,
        )
        self.velocity = CGVector(
            dx: velocity.dx.isFinite ? velocity.dx : 0,
            dy: velocity.dy.isFinite ? velocity.dy : 0,
        )
    }

    public var isActive: Bool { phase != .idle }

    public var isHovered: Bool { phase == .hovered }

    public var isPressed: Bool { phase == .pressed || phase == .dragging }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable
public final class SurfaceInteractionChannel {
    public private(set) var current: SurfaceInteraction

    public init(initial: SurfaceInteraction = .idle) {
        current = initial
    }

    public func update(_ interaction: SurfaceInteraction) {
        guard current != interaction else { return }
        current = interaction
    }

    public func reset() {
        update(.idle)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    public var motionPolicy: MotionPolicy {
        max(requestedMotionPolicy, accessibilityReduceMotion ? .reduced : .system)
    }

    @Entry fileprivate var requestedMotionPolicy: MotionPolicy = .system
    @Entry public var renderActivity: RenderActivity = .active
    @Entry public var surfaceInteractionChannel: SurfaceInteractionChannel?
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

    public func renderActivity(_ activity: RenderActivity) -> some View {
        transformEnvironment(\.renderActivity) { inherited in
            inherited = inherited.merged(with: activity)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MotionPolicyScope: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.motionScale) private var scale

    func body(content: Content) -> some View {
        content.transaction { transaction in
            guard policy != .system else { return }
            policy.apply(to: &transaction, reducedAnimation: scale.reducedCrossfadeAnimation)
        }
    }
}

private struct MotionAnimationModifier<Value: Equatable>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.motionScale) private var scale
    let animation: Animation?
    let value: Value
    let fallback: MotionFallback
    let isTracking: Bool

    func body(content: Content) -> some View {
        content.transaction(value: value) { transaction in
            policy.apply(
                to: &transaction,
                animation: animation,
                fallback: fallback,
                isTracking: isTracking,
                reducedAnimation: scale.reducedCrossfadeAnimation,
            )
        }
    }
}
