public import CoreGraphics
internal import Desktop
public import Foundation
internal import Observation
internal import OrderedCollections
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

    public func permits(spatial: Bool) -> Bool { spatial ? permitsSpatialMotion : permitsCrossfade }

    // --- [RESOLUTION]

    public func effectivePolicy(for fallback: MotionFallback) -> Self {
        switch (self, fallback) {
        case (.reduced, .cut), (.disabled, _): .disabled
        case (.system, _), (.reduced, .fade): self
        }
    }

    public func resolve(_ animation: Animation?, fallback: MotionFallback = .fade, isTracking: Bool = false, reducedAnimation: Animation = MotionScale.reducedCrossfade) -> Animation? {
        switch (effectivePolicy(for: fallback), isTracking) {
        case (.system, _): animation
        case (.reduced, false): animation.map { _ in reducedAnimation }
        case (.reduced, true), (.disabled, _): nil
        }
    }

    public func apply(
        to transaction: inout Transaction, animation: Animation? = nil, fallback: MotionFallback = .fade, isTracking: Bool = false, reducedAnimation: Animation = MotionScale.reducedCrossfade
    ) { transaction = resolving(transaction, animation: animation ?? transaction.animation, fallback: fallback, isTracking: isTracking, reducedAnimation: reducedAnimation) }

    package func resolving(_ transaction: Transaction, animation: Animation?, fallback: MotionFallback, isTracking: Bool, reducedAnimation: Animation) -> Transaction {
        var resolved = transaction
        resolved.animation = resolve(animation, fallback: fallback, isTracking: isTracking, reducedAnimation: reducedAnimation)
        resolved.disablesAnimations = effectivePolicy(for: fallback) == .disabled
        return transaction.disablesAnimations ? transaction : resolved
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

    public var frameInterval: TimeInterval? { effectiveHz.flatMap { hz in hz > 0 ? 1.0 / Double(hz) : nil } }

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

        fileprivate var priority: Int {
            switch self {
            case .idle: 0
            case .hovered: 1
            case .pressed: 2
            case .dragging: 3
            }
        }
    }

    public static let idle = Self()

    public let phase: Phase
    public let normalizedLocation: CGPoint
    public let velocity: CGVector

    public init(phase: Phase = .idle, normalizedLocation: CGPoint = CGPoint(x: 0.5, y: 0.5), velocity: CGVector = .zero) {
        self.phase = phase
        self.normalizedLocation = CGPoint(x: normalizedLocation.x.isFinite ? min(max(normalizedLocation.x, 0), 1) : 0.5, y: normalizedLocation.y.isFinite ? min(max(normalizedLocation.y, 0), 1) : 0.5)
        self.velocity = velocity.finiteOrZero
    }

    public var isActive: Bool { phase != .idle }

    public var isHovered: Bool { phase == .hovered }

    public var isPressed: Bool { phase == .pressed || phase == .dragging }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable public final class SurfaceInteractionChannel {
    public private(set) var current: SurfaceInteraction
    private let manualSource = UUID()
    @ObservationIgnored private var sources: OrderedDictionary<UUID, SurfaceInteraction> = [:]
    @ObservationIgnored private var idle = SurfaceInteraction.idle

    public init(initial: SurfaceInteraction = .idle) {
        current = initial
        idle = initial.isActive ? .idle : initial
        sources[manualSource] = initial.isActive ? initial : nil
    }

    public func update(_ interaction: SurfaceInteraction) { update(interaction, from: manualSource) }

    public func reset() { update(nil, from: manualSource) }

    func update(_ interaction: SurfaceInteraction?, from source: UUID) {
        sources[source] = nil
        sources[source] = interaction.flatMap { contribution in contribution.isActive ? contribution : nil }
        switch (source == manualSource, interaction?.isActive) {
        case (true, false), (true, nil): idle = interaction ?? .idle
        default: break
        }
        current = sources.values.reversed().max { first, second in first.phase.priority < second.phase.priority } ?? idle
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    public var motionPolicy: MotionPolicy { max(requestedMotionPolicy, accessibilityReduceMotion ? .reduced : .system) }

    @Entry package var requestedMotionPolicy: MotionPolicy = .system
    @Entry public var renderActivity: RenderActivity = .active
    @Entry public var surfaceInteractionChannel: SurfaceInteractionChannel?
}

extension View {
    public func trackingMotionVelocity(_ enabled: Bool = true) -> some View { transaction { transaction in transaction.tracksVelocity = enabled } }

    public func renderActivity(_ activity: RenderActivity) -> some View { transformEnvironment(\.renderActivity) { inherited in inherited = inherited.merged(with: activity) } }

    public func motionAnimation<Content: View>(
        _ token: MotionScale.Token, fallback: MotionFallback = .cut, isTracking: Bool = false, @ContentBuilder body: @escaping (PlaceholderContentView<Self>) -> Content
    ) -> some View { MotionAnimationScope(source: self, animation: { scale in scale.spring(for: token).map { .spring($0) } }, fallback: fallback, isTracking: isTracking, transform: body) }

    public func motionAnimation<Content: View>(
        _ animation: Animation?, fallback: MotionFallback = .cut, isTracking: Bool = false, @ContentBuilder body: @escaping (PlaceholderContentView<Self>) -> Content
    ) -> some View { MotionAnimationScope(source: self, animation: { _ in animation }, fallback: fallback, isTracking: isTracking, transform: body) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MotionAnimationScope<Source: View, Content: View>: View {
    @Environment(\.motionPolicy) private var policy
    @Environment(\.theme) private var theme

    let source: Source
    let animation: (MotionScale) -> Animation?
    let fallback: MotionFallback
    let isTracking: Bool
    let transform: (PlaceholderContentView<Source>) -> Content

    var body: some View {
        let scale = theme.motion
        let requested = animation(scale)
        let reduced = scale.reducedCrossfadeAnimation
        return source.transaction(
            { transaction in transaction = policy.resolving(transaction, animation: requested, fallback: fallback, isTracking: isTracking, reducedAnimation: reduced) }, body: transform)
    }
}
