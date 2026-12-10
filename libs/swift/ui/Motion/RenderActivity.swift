public import CoreGraphics
public import Foundation
import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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
    @Entry public var renderActivity: RenderActivity = .active
    @Entry public var surfaceInteractionChannel: SurfaceInteractionChannel?
}

extension View {
    public func renderActivity(_ activity: RenderActivity) -> some View {
        transformEnvironment(\.renderActivity) { inherited in
            inherited = inherited.merged(with: activity)
        }
    }
}
