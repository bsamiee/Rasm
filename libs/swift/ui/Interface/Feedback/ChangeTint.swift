public import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct ChangeTint<Value: Comparable>: ViewModifier {
    @Environment(\.theme.motion) private var motion
    @Environment(\.motionPolicy) private var policy
    @State private var tint: SolvedColorScheme.Role?

    let value: Value
    let rising: SolvedColorScheme.Role
    let falling: SolvedColorScheme.Role

    func body(content: Content) -> some View {
        let animation = motion.animation(.snappy, policy: policy)
        content.foregroundStyle(tint.map { AnyShapeStyle(.theme($0)) } ?? AnyShapeStyle(.foreground)).onChange(of: value) { old, new in
            withAnimation(animation, completionCriteria: .removed) {
                tint = new > old ? rising : falling
            } completion: {
                withAnimation(animation) { tint = nil }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func changeTint(of value: some Comparable, rising: SolvedColorScheme.Role = .success, falling: SolvedColorScheme.Role = .destructive) -> some View {
        modifier(ChangeTint(value: value, rising: rising, falling: falling))
    }
}
