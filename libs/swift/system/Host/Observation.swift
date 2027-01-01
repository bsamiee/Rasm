// --- [TYPES] ---------------------------------------------------------------------------

final class Registration: Sendable {
    private let end: @Sendable () -> Void

    init(end: @escaping @Sendable () -> Void) { self.end = end }

    deinit { end() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AsyncStream where Element: Sendable {
    init<Owners: Collection & Sendable, Failure: Error>(bufferingPolicy: Continuation.BufferingPolicy, observing register: (Continuation) throws(Failure) -> Owners) throws(Failure) {
        let (stream, continuation) = Self.makeStream(bufferingPolicy: bufferingPolicy)
        let owners = try register(continuation)
        switch owners.first {
        case nil: continuation.finish()
        case .some: continuation.onTermination = { _ in extendLifetime(owners) }
        }
        self = stream
    }
}
