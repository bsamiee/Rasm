public import CoreGraphics
public import QuartzCore
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct PolicyTransition<Base: Transition>: Transition {
    public let base: Base
    public let policy: MotionPolicy
    public let fallback: MotionFallback

    public init(_ base: Base, policy: MotionPolicy, fallback: MotionFallback = .fade) {
        self.base = base
        self.policy = policy
        self.fallback = fallback
    }

    public func body(content: Content, phase: TransitionPhase) -> some View {
        switch (policy, fallback) {
            case (.system, _):
                base.apply(content: content, phase: phase)
            case (.reduced, .fade):
                OpacityTransition().apply(content: content, phase: phase)
            case (.reduced, .cut), (.disabled, _):
                content
        }
    }
}

extension PolicyTransition: Sendable where Base: Sendable {}

public struct ScaleFadeTransition: Transition, Sendable {
    public let scale: CGFloat
    public let anchor: UnitPoint
    public let blur: CGFloat

    public init(scale: CGFloat = 0.92, anchor: UnitPoint = .center, blur: CGFloat = 0) {
        self.scale = scale.isFinite && scale > 0 ? scale : 0.92
        self.anchor = anchor
        self.blur = blur.isFinite && blur >= 0 ? blur : 0
    }

    public func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .scaleEffect(phase.isIdentity ? 1 : scale, anchor: anchor)
            .blur(radius: phase.isIdentity ? 0 : blur)
            .opacity(phase.isIdentity ? 1 : 0)
    }
}

public struct SlideFadeTransition: Transition, Sendable {
    public let edge: Edge
    public let offset: CGFloat

    public init(edge: Edge, offset: CGFloat = 16) {
        self.edge = edge
        self.offset = offset.isFinite && offset >= 0 ? offset : 16
    }

    public func body(content: Content, phase: TransitionPhase) -> some View {
        let sign: CGFloat = phase == .willAppear ? -1 : 1
        let shift: CGSize =
            switch (phase.isIdentity, edge) {
                case (true, _): .zero
                case (false, .leading): CGSize(width: -offset * sign, height: 0)
                case (false, .trailing): CGSize(width: offset * sign, height: 0)
                case (false, .top): CGSize(width: 0, height: -offset * sign)
                case (false, .bottom): CGSize(width: 0, height: offset * sign)
            }
        content
            .offset(shift)
            .opacity(phase.isIdentity ? 1 : 0)
    }
}

public struct GlassMaterializeTransition: Transition, Sendable {
    public let scale: CGFloat

    public init(scale: CGFloat = 0.96) {
        self.scale = scale.isFinite && scale > 0 ? scale : 0.96
    }

    public func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .scaleEffect(phase.isIdentity ? 1 : scale)
            .opacity(phase.isIdentity ? 1 : 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Transition where Self == ScaleFadeTransition {
    public static func scaleFade(
        scale: CGFloat = 0.92,
        anchor: UnitPoint = .center,
        blur: CGFloat = 0,
    ) -> ScaleFadeTransition {
        ScaleFadeTransition(scale: scale, anchor: anchor, blur: blur)
    }
}

extension Transition where Self == SlideFadeTransition {
    public static func slideFade(edge: Edge, offset: CGFloat = 16) -> SlideFadeTransition {
        SlideFadeTransition(edge: edge, offset: offset)
    }
}

extension Transition where Self == GlassMaterializeTransition {
    public static func glassMaterialize(scale: CGFloat = 0.96) -> GlassMaterializeTransition {
        GlassMaterializeTransition(scale: scale)
    }
}

extension Transition {
    public func respectingPolicy(_ policy: MotionPolicy, fallback: MotionFallback = .fade) -> PolicyTransition<Self> {
        PolicyTransition(self, policy: policy, fallback: fallback)
    }
}

extension View {
    public func motionTransition(
        _ transition: some Transition,
        isPresented: Bool,
        animation: Animation = .smooth,
        reduced: MotionFallback = .fade,
    ) -> some View {
        modifier(
            MotionTransitionModifier(
                transition: transition,
                isPresented: isPresented,
                animation: animation,
                fallback: reduced,
            )
        )
    }

    public func policyGlassTransition(
        _ transition: GlassEffectTransition = .materialize,
        fallback: MotionFallback = .fade,
    ) -> some View {
        modifier(PolicyGlassTransitionModifier(transition: transition, fallback: fallback))
    }
}

extension CALayer {
    @MainActor
    public func scrub(progress: Double, duration: CFTimeInterval) {
        let clamped = progress.isFinite ? min(max(progress, 0), 1) : 0
        speed = 0
        timeOffset = duration.isFinite && duration > 0 ? clamped * duration : 0
    }
}

extension CAAnimation {
    public static func subrangeGroup(
        _ animations: [CAAnimation],
        startOffset: CFTimeInterval,
        duration: CFTimeInterval,
    ) -> CAAnimationGroup {
        let group = CAAnimationGroup()
        group.animations = animations
        group.beginTime = startOffset.isFinite ? startOffset : 0
        group.duration = duration.isFinite ? max(0, duration) : 0
        return group
    }

    public static func keyframeSegments(
        keyPath: String,
        values: [some Sendable],
        keyTimes: [Double],
        duration: CFTimeInterval,
    ) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.keyTimes = keyTimes.map(NSNumber.init(value:))
        animation.duration = duration.isFinite ? max(0, duration) : 0
        return animation
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MotionTransitionModifier<Presentation: Transition>: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    @State private var presentedPolicy: MotionPolicy?
    let transition: Presentation
    let isPresented: Bool
    let animation: Animation
    let fallback: MotionFallback

    func body(content: Content) -> some View {
        let transitionPolicy = policy.effectivePolicy(for: fallback)
        ZStack {
            if isPresented {
                content
                    .transaction { transaction in
                        policy.apply(to: &transaction, fallback: fallback)
                    }
                    .transition(transition.respectingPolicy(policy, fallback: fallback))
            }
        }
        .allowsHitTesting(isPresented)
        .accessibilityHidden(true, isEnabled: !isPresented)
        .transaction(value: isPresented) { transaction in
            let changedPolicy = !isPresented && presentedPolicy != policy
            let effectivePolicy: MotionPolicy = changedPolicy ? .disabled : transitionPolicy
            effectivePolicy.apply(to: &transaction, animation: animation, fallback: fallback)
        }
        .onChange(of: isPresented ? policy : nil, initial: true) { _, presented in
            presentedPolicy = presented ?? presentedPolicy
        }
    }
}

private struct PolicyGlassTransitionModifier: ViewModifier {
    @Environment(\.motionPolicy) private var policy
    let transition: GlassEffectTransition
    let fallback: MotionFallback

    func body(content: Content) -> some View {
        let effective: GlassEffectTransition =
            switch (policy, fallback) {
                case (.system, _): transition
                case (.reduced, .fade): .materialize
                case (.reduced, .cut), (.disabled, _): .identity
            }
        content.glassEffectTransition(effective)
    }
}
