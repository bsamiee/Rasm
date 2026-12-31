// --- [TYPES] ---------------------------------------------------------------------------

struct Registrations<Value: Sendable>: Sendable {
    var entries: [UInt: Value] = [:]
    private var next: UInt = 1

    mutating func add(_ value: Value) -> UInt {
        defer { next += 1 }
        entries[next] = value
        return next
    }
}
