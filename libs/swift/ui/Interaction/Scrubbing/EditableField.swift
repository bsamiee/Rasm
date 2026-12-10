public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

@MainActor
public struct EditableField<ID: Hashable, Value> {
    public let id: ID
    private let read: @MainActor (ID) -> Value?
    private let write: @MainActor (ID, Value, Value, Transaction) -> Value?

    public init(
        id: ID,
        read: @escaping @MainActor (_ id: ID) -> Value?,
        commit: @escaping @MainActor (_ id: ID, _ expected: Value, _ proposed: Value, _ transaction: Transaction) -> Value?,
    ) {
        self.id = id
        self.read = read
        self.write = commit
    }

    public var value: Value? {
        read(id)
    }

    @discardableResult
    public func commit(
        _ proposed: Value,
        replacing expected: Value,
        transaction: Transaction = .init(),
    ) -> Value? {
        write(id, expected, proposed, transaction)
    }

    public func binding(fallback: @autoclosure @escaping @MainActor () -> Value) -> Binding<Value> {
        Binding(
            get: { read(id) ?? fallback() },
            set: { proposed, transaction in
                let expected = read(id) ?? fallback()
                _ = write(id, expected, proposed, transaction)
            },
        )
    }
}
