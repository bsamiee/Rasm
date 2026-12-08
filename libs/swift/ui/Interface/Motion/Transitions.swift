public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MotionFallback: Sendable {
    case fade
    case cut
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func motionTransition(
        _ transition: some Transition,
        isPresented: Bool,
        animation: Animation = .smooth,
        reduced: MotionFallback = .fade,
    ) -> some View {
        modifier(
            MotionTransition(
                transition: transition,
                isPresented: isPresented,
                animation: animation,
                fallback: reduced,
            )
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MotionTransition<Presentation: Transition>: ViewModifier {
    @Environment(\.motionPreference) private var preference
    @State private var presentedPreference: MotionPreference?
    let transition: Presentation
    let isPresented: Bool
    let animation: Animation
    let fallback: MotionFallback

    func body(content: Content) -> some View {
        let (presentation, cuts): (AnyTransition, Bool) =
            switch (preference, fallback) {
                case (.system, _): (AnyTransition(transition), false)
                case (.reduced, .fade): (AnyTransition(OpacityTransition().animation(.easeOut(duration: 0.12))), false)
                case (.reduced, .cut), (.disabled, _): (.identity, true)
            }
        ZStack {
            if isPresented {
                content
                    .transaction { transaction in
                        if preference != .system { transaction.animation = nil }
                    }
                    .transition(presentation)
            }
        }
        .allowsHitTesting(isPresented)
        .accessibilityHidden(true, isEnabled: !isPresented)
        .transaction(value: isPresented) { transaction in
            if cuts || (!isPresented && presentedPreference != preference) {
                transaction.disablesAnimations = true
            }
            transaction.animation = preference == .system && !transaction.disablesAnimations ? animation : nil
        }
        .onChange(of: isPresented ? preference : nil, initial: true) { _, presented in
            if let presented {
                presentedPreference = presented
            }
        }
    }
}
