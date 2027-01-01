// --- [OPERATIONS] ----------------------------------------------------------------------

extension Task where Success == Never, Failure == Never {
    public static func withPriorityForwarded<Value, E: Error>(to task: Task<some Sendable, some Error>?, _ operation: nonisolated(nonsending) () async throws(E) -> Value) async throws(E) -> Value {
        switch task {
        case nil: try await operation()
        case let task?:
            try await withTaskPriorityEscalationHandler { () async throws(E) in
                task.escalatePriority(to: currentPriority)
                return try await operation()
            } onPriorityEscalated: { _, priority in
                task.escalatePriority(to: priority)
            }
        }
    }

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
        in limit: C.Duration, tolerance: C.Duration? = nil, clock: C = SuspendingClock(), _ work: @escaping @Sendable () async throws(E) -> Value
    ) async throws(E) -> Value? { try await limit > .zero ? withDeadline(at: clock.now.advanced(by: limit), tolerance: tolerance, clock: clock, work) : nil }

    public static func withDeadline<Value: Sendable, E: Error, C: Clock>(
        at deadline: C.Instant, tolerance: C.Duration? = nil, clock: C, _ work: @escaping @Sendable () async throws(E) -> Value
    ) async throws(E) -> Value? {
        try await clock.now < deadline
            ? race(
                { () async throws(E) -> Value? in
                    let outcome = clock.now < deadline ? await Result(catching: work) : nil
                    return try outcome.flatMap { result throws(E) in clock.now < deadline ? .some(try result.get()) : nil }
                }, against: { (try? await clock.sleep(until: deadline, tolerance: tolerance)) != nil && !Task.isCancelled ? .success(nil) : nil }) : nil
    }

    public static func withDeadline<Value: Sendable, E: Error, C: Clock>(
        in limit: C.Duration, tolerance: C.Duration? = nil, clock: C = SuspendingClock(), or failure: @autoclosure () -> E, _ work: @escaping @Sendable () async throws(E) -> Value
    ) async throws(E) -> Value { try await require(withDeadline(in: limit, tolerance: tolerance, clock: clock, work), or: failure) }

    public static func withDeadline<Value: Sendable, E: Error, C: Clock>(
        at deadline: C.Instant, tolerance: C.Duration? = nil, clock: C, or failure: @autoclosure () -> E, _ work: @escaping @Sendable () async throws(E) -> Value
    ) async throws(E) -> Value { try await require(withDeadline(at: deadline, tolerance: tolerance, clock: clock, work), or: failure) }

    public static func waitForCancellation() async throws(CancellationError) -> Never { try await Deferred<Never, Never>().value() }

    private static func require<Value, E: Error>(_ answer: Value?, or failure: () -> E) throws(E) -> Value {
        switch answer {
        case let value?: value
        case nil: throw failure()
        }
    }
}
