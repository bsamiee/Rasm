// --- [OPERATIONS] ----------------------------------------------------------------------

extension Task where Success == Never, Failure == Never {
    package static func race<Value: Sendable, E: Error>(
        _ work: @escaping @Sendable () async throws(E) -> Value,
        against rival: @escaping @Sendable () async throws(E) -> Value,
    ) async throws(E) -> Value {
        try await race(work, until: { await Result(catching: rival) })
    }

    package static func withTimeout<Value: Sendable, E: Error>(
        _ timeout: Duration,
        expired: E,
        clock: some Clock<Duration> = SuspendingClock(),
        _ work: @escaping @Sendable () async throws(E) -> Value,
    ) async throws(E) -> Value {
        try await race(work) { () async -> Result<Value, E>? in
            do {
                try await clock.sleep(for: timeout)
                return .failure(expired)
            } catch {
                return nil
            }
        }
    }

    package static func withTimeout<Value: Sendable, E: Error>(
        _ timeout: Duration,
        clock: some Clock<Duration> = SuspendingClock(),
        _ work: @escaping @Sendable () async throws(E) -> Value,
    ) async throws(E) -> Value? {
        try await race(
            { () async throws(E) -> Value? in try await work() },
            until: { () async -> Result<Value?, E>? in
                do {
                    try await clock.sleep(for: timeout)
                    return .success(nil)
                } catch {
                    return nil
                }
            },
        )
    }

    package static func withTimeout<Value: Sendable, E: Error>(
        _ timeout: Duration,
        expired: E,
        cancelled: E,
        clock: some Clock<Duration> = SuspendingClock(),
        _ work: @escaping @Sendable (_ completionHandler: @escaping @Sendable (Result<Value, E>) -> Void) -> Void,
    ) async throws(E) -> Value {
        try await withTimeout(timeout, expired: expired, clock: clock) { () async throws(E) -> Value in
            let (outcomes, outcome) = AsyncStream<Result<Value, E>>.makeStream(bufferingPolicy: .bufferingOldest(1))
            if !Task<Never, Never>.isCancelled { work { completed in outcome.yield(completed) } }
            for await completed in outcomes { return try completed.get() }
            throw cancelled
        }
    }

    package static func race<Value: Sendable, E: Error>(
        _ work: @escaping @Sendable () async throws(E) -> Value,
        until rival: @escaping @Sendable () async -> Result<Value, E>?,
    ) async throws(E) -> Value {
        try await withTaskGroup(of: Result<Value, E>?.self) { group in
            group.addTask(name: "work") { await Result(catching: work) }
            group.addTask(name: "rival") { await rival() }
            for await finished in group {
                guard let finished else { continue }
                group.cancelAll()
                return finished
            }
            preconditionFailure("Task group ended without a work outcome")
        }
        .get()
    }
}
