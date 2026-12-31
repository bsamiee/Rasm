// --- [OPERATIONS] ----------------------------------------------------------------------

extension Task where Success == Never, Failure == Never {
    public static func race<Value: Sendable, E: Error>(
        _ work: @escaping @Sendable () async throws(E) -> Value, against rival: @escaping @Sendable () async -> Result<Value, E>?
    ) async throws(E) -> Value {
        try await withTaskGroup(of: Result<Value, E>?.self) { group in
            defer { group.cancelAll() }
            group.addTask { await Result(catching: work) }
            group.addTask { await rival() }
            while let outcome = await group.next() {
                switch outcome {
                case let result?: return result
                case nil: continue
                }
            }
            preconditionFailure("The work must return an outcome")
        }.get()
    }

    public static func withDeadline<Value: Sendable, E: Error, C: Clock>(
        in limit: C.Duration, clock: C = SuspendingClock(), _ work: @escaping @Sendable () async throws(E) -> Value
    ) async throws(E) -> Value? { try await limit > .zero ? withDeadline(at: clock.now.advanced(by: limit), clock: clock, work) : nil }

    public static func withDeadline<Value: Sendable, E: Error, C: Clock>(at deadline: C.Instant, clock: C, _ work: @escaping @Sendable () async throws(E) -> Value) async throws(E) -> Value? {
        try await clock.now >= deadline
            ? nil
            : race(
                { () async throws(E) -> Value? in
                    let outcome = clock.now < deadline ? await Result(catching: work) : nil
                    return clock.now < deadline ? try outcome?.get() : nil
                }, against: { (try? await clock.sleep(until: deadline, tolerance: nil)).flatMap { _ in Task.isCancelled ? nil : .success(nil) } })
    }

    package static func waitForCancellation() async throws(CancellationError) -> Never { try await Deferred<Never, Never>().value() }
}
