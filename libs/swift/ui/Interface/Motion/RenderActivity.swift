public import Foundation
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var renderActivity: RenderActivity = .active }

extension View { public func renderActivity(_ activity: RenderActivity) -> some View { transformEnvironment(\.renderActivity) { inherited in inherited = inherited.merged(with: activity) } } }
