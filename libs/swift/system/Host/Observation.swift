// --- [TYPES] ---------------------------------------------------------------------------

struct PerIterator<Base: AsyncSequence & Sendable>: AsyncSequence, Sendable {
    private let make: @Sendable () -> Base

    init(_ make: @escaping @Sendable () -> Base) { self.make = make }

    func makeAsyncIterator() -> Base.AsyncIterator { make().makeAsyncIterator() }
}

final class Registration: Sendable {
    private let end: @Sendable () -> Void

    init(end: @escaping @Sendable () -> Void) { self.end = end }

    deinit { end() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AsyncStream where Element: Sendable {
    init<Owner: Sendable, Failure: Error>(
        bufferingPolicy: Continuation.BufferingPolicy, observing register: (Continuation) throws(Failure) -> [Owner]
    ) throws(Failure) {
        let (stream, continuation) = Self.makeStream(bufferingPolicy: bufferingPolicy)
        let owners = try register(continuation)
        continuation.onTermination = { _ in extendLifetime(owners) }
        (owners.isEmpty ? continuation : nil)?.finish()
        self = stream
    }
}
