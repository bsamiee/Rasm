// --- [TYPES] ---------------------------------------------------------------------------

public protocol Editable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Editable {
    public consuming func with<E: Error>(_ edit: (inout Self) throws(E) -> Void) throws(E) -> Self {
        try edit(&self)
        return self
    }
}
