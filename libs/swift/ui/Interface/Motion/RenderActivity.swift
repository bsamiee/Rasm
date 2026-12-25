public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum RenderActivity: Hashable, Sendable {
    @MemberwiseInit(.public) public struct Policy: Hashable, Sendable {
        public var saving: RenderActivity = .throttled(hz: 60)
        public var hot: RenderActivity = .throttled(hz: 30)
        public var critical: RenderActivity = .throttled(hz: 15)

        public func activity(under load: PowerMonitor.Load) -> RenderActivity {
            switch load {
            case .nominal: .active
            case .saving: saving
            case .hot: hot
            case .critical: critical
            }
        }
    }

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

private struct RenderActivityModifier: ViewModifier {
    @Environment(\.powerMonitor) private var monitor
    @Environment(\.renderActivityPolicy) private var policy
    @Environment(\.systemPrefersReducedResourceUsage) private var prefersReducedUsage
    let activity: RenderActivity

    func body(content: Content) -> some View {
        let source = monitor ?? PowerMonitor.shared
        let limit = activity.merged(with: policy.activity(under: source.load(prefersReducedUsage: prefersReducedUsage)))
        content.transformEnvironment(\.renderActivity) { inherited in inherited = inherited.merged(with: limit) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var renderActivity: RenderActivity = .active
    @Entry public var renderActivityPolicy = RenderActivity.Policy()
}

extension View { public func renderActivity(_ activity: RenderActivity = .active) -> some View { modifier(RenderActivityModifier(activity: activity)) } }
