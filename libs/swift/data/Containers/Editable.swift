// --- [TYPES] ---------------------------------------------------------------------------

public protocol Editable: ~Copyable {}

extension Editable where Self: ~Copyable {
    public consuming func with<E: Error>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self {
        try edit(&self)
        return self
    }
}
