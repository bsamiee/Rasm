// --- [OPERATIONS] ----------------------------------------------------------------------

extension Task where Success == Never, Failure == Never {
    public static func race<Value: Sendable, E: Error>(
        _ work: @escaping @Sendable () async throws(E) -> Value, against rival: @escaping @Sendable () async -> Result<Value, E>?
    ) async throws(E) -> Value {
        try await withTaskGroup(of: Result<Value, E>?.self) { group in
            defer { group.cancelAll() }
            group.addTask { await Result(catching: work) }
            group.addTask { await rival() }
            return switch await group.compactMap(\.self).first(where: { _ in true }) {
            case let first?: first
            case nil: preconditionFailure("The work must return an outcome")
            }
        }.get()
    }

    public static func withDeadline<Value: Sendable, E: Error, C: Clock>(
        in limit: C.Duration, clock: C = SuspendingClock(), _ work: @escaping @Sendable () async throws(E) -> Value
    ) async throws(E) -> Value? { try await withDeadline(at: clock.now.advanced(by: limit), clock: clock, work) }

    public static func withDeadline<Value: Sendable, E: Error, C: Clock>(
        at deadline: C.Instant, clock: C, _ work: @escaping @Sendable () async throws(E) -> Value
    ) async throws(E) -> Value? {
        try await clock.now >= deadline
            ? nil
            : race(
                { () async throws(E) -> Value? in
                    let outcome = clock.now < deadline ? await Result(catching: work) : nil
                    return clock.now < deadline ? try outcome?.get() : nil
                }, against: { (try? await clock.sleep(until: deadline, tolerance: nil)).map { _ in .success(nil) } })
    }

    package static func waitForCancellation() async throws(CancellationError) -> Never { try await Deferred<Never, Never>().value() }
}
