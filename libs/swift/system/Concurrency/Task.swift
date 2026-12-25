// --- [OPERATIONS] ----------------------------------------------------------------------

extension Task where Success == Never, Failure == Never {
    public static func race<Value: Sendable, E: Error>(
        _ work: @escaping @Sendable () async throws(E) -> Value, against rival: @escaping @Sendable () async -> Result<Value, E>?
    ) async throws(E) -> Value {
        try await withTaskGroup(of: Result<Value, E>?.self) { group in
            defer { group.cancelAll() }
            group.addTask { await Result(catching: work) }
            group.addTask { await rival() }
            var answers = group.compactMap(\.self).makeAsyncIterator()
            return switch await answers.next(isolation: #isolation) {
            case let first?: first
            case nil: preconditionFailure("The work must return an outcome")
            }
        }.get()
    }

    public static func withDeadline<Value: Sendable, E: Error, C: Clock>(
        in limit: C.Duration, clock: C = SuspendingClock(), _ work: @escaping @Sendable () async throws(E) -> Value
    ) async throws(E) -> Value? {
        let deadline = clock.now.advanced(by: limit)
        return limit > .zero
            ? try await race(
                { () async throws(E) -> Value? in
                    let value = try await work()
                    return clock.now < deadline ? value : nil
                },
                against: {
                    switch await Result(catching: { try await clock.sleep(until: deadline, tolerance: nil) }) {
                    case .success: .success(nil)
                    case .failure: nil
                    }
                }) : nil
    }
}
