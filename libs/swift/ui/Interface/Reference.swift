// --- [TYPES] ---------------------------------------------------------------------------

final class Reference<Value>: Hashable {
    let value: Value

    init(_ value: Value) { self.value = value }

    static func == (lhs: Reference, rhs: Reference) -> Bool { lhs === rhs }

    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

extension Reference: Sendable where Value: Sendable {}
