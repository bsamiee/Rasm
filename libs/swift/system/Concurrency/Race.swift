// --- [OPERATIONS] ----------------------------------------------------------------------

extension Task where Success == Never, Failure == Never {
    public static func race<Value: Sendable, E: Error>(_ work: @escaping @Sendable () async throws(E) -> Value, against rival: @escaping @Sendable () async throws(E) -> Value) async throws(E) -> Value
    { try await race(work, until: { await Result(catching: rival) }) }

    public static func race<Value: Sendable, E: Error>(_ work: @escaping @Sendable () async throws(E) -> Value, until rival: @escaping @Sendable () async -> Result<Value, E>?) async throws(E) -> Value
    {
        try await withTaskGroup(of: Result<Value, E>?.self) { group in
            group.addTask { await Result(catching: work) }
            group.addTask { await rival() }
            defer { group.cancelAll() }
            var answers = group.compactMap(\.self).makeAsyncIterator()
            return switch await answers.next(isolation: #isolation) {
            case let first?: first
            case nil: preconditionFailure("The work must return an outcome")
            }
        }.get()
    }

    public static func withTimeout<Value: Sendable, E: Error>(
        _ timeout: Duration, expired: E, clock: some Clock<Duration> = SuspendingClock(), _ work: @escaping @Sendable () async throws(E) -> Value
    ) async throws(E) -> Value {
        switch try await withTimeout(timeout, clock: clock, work) {
        case let value?: value
        case nil: throw expired
        }
    }

    public static func withTimeout<Value: Sendable, E: Error>(
        _ timeout: Duration, clock: some Clock<Duration> = SuspendingClock(), _ work: @escaping @Sendable () async throws(E) -> Value
    ) async throws(E) -> Value? { try await withDeadline(clock.now.advanced(by: timeout), clock: clock, work) }

    public static func withDeadline<Value: Sendable, E: Error, C: Clock>(_ deadline: C.Instant, clock: C, _ work: @escaping @Sendable () async throws(E) -> Value) async throws(E) -> Value? {
        clock.now < deadline
            ? try await race(
                { () async throws(E) -> Value? in
                    switch clock.now < deadline {
                    case true: return try await Result(catching: work).map { clock.now < deadline ? $0 : nil }.get()
                    case false: return nil
                    }
                },
                until: {
                    do {
                        try await clock.sleep(until: deadline, tolerance: nil)
                        return .success(nil)
                    } catch { return nil }
                }) : nil
    }

    public static func withTimeout<Value: Sendable, E: Error>(
        _ timeout: Duration, expired: E, cancelled: E, clock: some Clock<Duration> = SuspendingClock(),
        registering start: @escaping @Sendable (_ completionHandler: @escaping @Sendable (Result<Value, E>) -> Void) -> (@Sendable () -> Void)?
    ) async throws(E) -> Value {
        try await withTimeout(timeout, expired: expired, clock: clock) { () async throws(E) in
            let slot = ContinuationSlot<Value, E>()
            var stop: (@Sendable () -> Void)?
            defer { stop?() }
            return try await withTaskCancellationHandler { () async throws(E) in
                try await slot.wait { stop = start(slot.resolve) }
            } onCancel: {
                slot.resolve(.failure(cancelled))
            }
        }
    }
}
