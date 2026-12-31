public import Color
internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct ChangeTint<Value: Comparable>: ViewModifier {
    @Environment(\.theme.motion) private var motion
    @Environment(\.motionPolicy) private var policy

    @State private var change: (id: UUID, role: SolvedColorScheme.Role)?

    let value: Value
    let rising: SolvedColorScheme.Role
    let falling: SolvedColorScheme.Role

    func body(content: Content) -> some View {
        let animation = motion.animation(.snappy, policy: policy)
        content.foregroundStyle(change.map { AnyShapeStyle(.theme($0.role)) } ?? AnyShapeStyle(.foreground)).onChange(of: value) { old, new in
            let next = (new > old ? rising : new < old ? falling : nil).map { role in (id: UUID(), role: role) }
            withAnimation(animation, completionCriteria: .removed) {
                change = next
            } completion: {
                withAnimation(animation) { change = change?.id == next?.id ? nil : change }
            }
        }.onChange(of: policy) { change = policy == .disabled ? nil : change }.onDisappear { change = nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func changeTint(of value: some Comparable, rising: SolvedColorScheme.Role = .success, falling: SolvedColorScheme.Role = .destructive) -> some View {
        modifier(ChangeTint(value: value, rising: rising, falling: falling))
    }
}
