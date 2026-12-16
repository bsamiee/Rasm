internal import CoreGraphics
internal import Interface
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

extension ImageTransition: Transition {
    @MainActor public func body(content: Content, phase: TransitionPhase) -> some View {
        content.modifier(AnimatedTransition(transition: self, animatableData: phase.isIdentity ? 0 : 1)).environment(\.surfaceEffectColors, authoredColors)
    }
}

private nonisolated struct AnimatedTransition: ViewModifier, Animatable {
    @Environment(\.surfaceEffectContext) private var context
    var policy = EffectPolicy()
    let transition: ImageTransition
    var animatableData: Double

    @MainActor func body(content: Content) -> some View {
        let progress = transitionProgress(animatableData)
        let budget = policy.budget
        let spatial = policy.motion.permitsSpatialMotion && budget.permitsShaders && !budget.prefersTransitionCrossfade
        let enabled = spatial && progress > 0
        return content.opacity(spatial ? 1 : 1 - Double(progress)).visualEffect { [transition, context] view, proxy in
            let pass = enabled ? transition.pass(in: proxy.size, progress: CGFloat(progress), destination: nil, context: context, budget: budget) : .disabled
            return view.applying(pass, isEnabled: enabled)
        }
    }
}
