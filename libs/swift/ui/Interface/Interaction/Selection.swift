public import SwiftUI

// --- [MODELS] ---------------------------------------------------------------------------

@MainActor
public struct EditableField<Value> {
    let id: AnyHashable
    private let read: @MainActor () -> Value?
    private let write: @MainActor (Value, Value, Transaction) -> Value?

    public init<ID: Hashable>(
        id: ID,
        read: @escaping @MainActor (_ id: ID) -> Value?,
        commit: @escaping @MainActor (_ id: ID, _ expected: Value, _ proposed: Value, _ transaction: Transaction) -> Value?,
    ) {
        self.id = AnyHashable(id)
        self.read = { read(id) }
        write = { expected, proposed, transaction in commit(id, expected, proposed, transaction) }
    }

    var value: Value? { read() }

    @discardableResult
    func commit(_ proposed: Value, replacing expected: Value, transaction: Transaction = .init()) -> Value? {
        write(expected, proposed, transaction)
    }
}

// --- [OPERATIONS] ------------------------------------------------------------------------

extension View {
    public func selectionCue<S: InsettableShape>(_ isSelected: Bool, in shape: S) -> some View {
        modifier(SelectionCue(isSelected: isSelected, shape: shape))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct SelectionCue<Border: InsettableShape>: ViewModifier {
    let isSelected: Bool
    let shape: Border
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @Environment(\.pixelLength) private var pixelLength

    func body(content: Content) -> some View {
        content
            .overlay {
                if isSelected, differentiate {
                    shape.strokeBorder(.primary, lineWidth: 2 * pixelLength)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
