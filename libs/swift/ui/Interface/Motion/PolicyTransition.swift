public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PolicyTransition<Base: Transition>: Transition {
    public static var properties: TransitionProperties { TransitionProperties(hasMotion: false) }

    @Environment(\.motionPolicy) private var policy

    fileprivate let base: Base
    fileprivate let limit: Motion.Policy
    fileprivate let fallback: Motion.Fallback

    public func body(content: Content, phase: TransitionPhase) -> some View {
        switch max(policy, limit).limited(by: fallback) {
        case .system: base.apply(content: content, phase: phase)
        case .reduced: OpacityTransition().apply(content: content, phase: phase)
        case .disabled: content
        }
    }
}

extension PolicyTransition: Sendable where Base: Sendable {}

public struct SlideTransition: Transition, Sendable {
    @Environment(\.configuredTheme.motion.slideFadeOffset) private var themeDistance

    fileprivate let edge: Edge
    fileprivate let distance: CGFloat?

    public func body(content: Content, phase: TransitionPhase) -> some View {
        let distance = distance ?? themeDistance
        let outward: CGSize =
            switch edge {
            case .top: CGSize(width: 0, height: -distance)
            case .bottom: CGSize(width: 0, height: distance)
            case .leading: CGSize(width: -distance, height: 0)
            case .trailing: CGSize(width: distance, height: 0)
            }
        content.offset(phase.isIdentity ? .zero : outward)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Transition {
    public func respectingPolicy(atLeast limit: Motion.Policy = .system, fallback: Motion.Fallback = .fade) -> PolicyTransition<Self> { PolicyTransition(base: self, limit: limit, fallback: fallback) }
}

extension Transition where Self == SlideTransition { public static func slide(toward edge: Edge, distance: CGFloat? = nil) -> Self { Self(edge: edge, distance: distance) } }
