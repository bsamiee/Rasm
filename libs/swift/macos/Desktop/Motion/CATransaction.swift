public import QuartzCore

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CATransaction {
    public static func withoutActions<Value: ~Copyable, Failure: Error>(_ change: () throws(Failure) -> Value) throws(Failure) -> Value {
        begin()
        defer { commit() }
        setDisableActions(true)
        return try change()
    }
}
