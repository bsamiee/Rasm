public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum MotionPreference: Equatable, Sendable {
    case system
    case reduced
    case disabled
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    public var motionPreference: MotionPreference {
        requestedMotion == .system && accessibilityReduceMotion ? .reduced : requestedMotion
    }

    @Entry fileprivate var requestedMotion: MotionPreference = .system
}

extension View {
    public func motionPreference(_ preference: MotionPreference) -> some View {
        modifier(MotionScope())
            .transformEnvironment(\.requestedMotion) { inherited in
                inherited =
                    switch (inherited, preference) {
                        case (.disabled, _), (_, .disabled): .disabled
                        case (.reduced, _), (_, .reduced): .reduced
                        case (.system, .system): .system
                    }
            }
    }

    public func motionAnimation(_ animation: Animation, value: some Equatable) -> some View {
        modifier(MotionAnimation(animation: animation, value: value))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct MotionScope: ViewModifier {
    @Environment(\.motionPreference) private var preference

    func body(content: Content) -> some View {
        content.transaction { transaction in
            guard preference != .system else { return }
            transaction.animation = nil
            if preference == .disabled {
                transaction.disablesAnimations = true
            }
        }
    }
}

private struct MotionAnimation<Value: Equatable>: ViewModifier {
    @Environment(\.motionPreference) private var preference
    let animation: Animation
    let value: Value

    func body(content: Content) -> some View {
        content.transaction(value: value) { transaction in
            switch preference {
                case .system where !transaction.disablesAnimations: transaction.animation = animation
                case .system: break
                case .reduced, .disabled: transaction.animation = nil
            }
        }
    }
}
