public import QuartzCore

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CATransaction {
    public static func withoutActions<Value>(_ change: () -> Value) -> Value {
        begin()
        setDisableActions(true)
        defer { commit() }
        return change()
    }
}
