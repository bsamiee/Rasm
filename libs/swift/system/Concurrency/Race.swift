// --- [OPERATIONS] ----------------------------------------------------------------------

extension Task where Success == Never, Failure == Never {
    package static func race<Value: Sendable, E: Error>(
        _ work: @escaping @Sendable () async throws(E) -> Value, against rival: @escaping @Sendable () async throws(E) -> Value
    ) async throws(E) -> Value { try await race(work, until: { do throws(E) { return .success(try await rival()) } catch { return .failure(error) } }) }

    package static func withTimeout<Value: Sendable, E: Error>(
        _ timeout: Duration, expired: E, clock: some Clock<Duration> = SuspendingClock(), _ work: @escaping @Sendable () async throws(E) -> Value
    ) async throws(E) -> Value {
        switch try await withTimeout(timeout, clock: clock, work) {
        case let value?: value
        case nil: throw expired
        }
    }

    package static func withTimeout<Value: Sendable, E: Error>(
        _ timeout: Duration, clock: some Clock<Duration> = SuspendingClock(), _ work: @escaping @Sendable () async throws(E) -> Value
    ) async throws(E) -> Value? {
        try await race(
            { () async throws(E) -> Value? in try await work() },
            until: {
                do {
                    try await clock.sleep(for: timeout);
                    return .success(nil)
                } catch { return nil }
            })
    }

    package static func withTimeout<Value: Sendable, E: Error>(
        _ timeout: Duration, expired: E, cancelled: E, clock: some Clock<Duration> = SuspendingClock(),
        _ work: @escaping @Sendable (_ completionHandler: @escaping @Sendable (Result<Value, E>) -> Void) -> Void
    ) async throws(E) -> Value {
        try await withTimeout(timeout, expired: expired, clock: clock) { () async throws(E) -> Value in
            let slot = ContinuationSlot<Value, E>()
            return try await withTaskCancellationHandler { () async throws(E) -> Value in
                try await withContinuation(of: Value.self, throwing: E.self) { continuation in
                    var incoming: Continuation<Value, E>? = continuation
                    guard slot.install(&incoming) else {
                        incoming.take()?.resume(throwing: cancelled)
                        return
                    }
                    work { slot.take()?.resume(with: $0) }
                }
            } onCancel: {
                slot.cancel(throwing: cancelled)
            }
        }
    }

    package static func race<Value: Sendable, E: Error>(
        _ work: @escaping @Sendable () async throws(E) -> Value, until rival: @escaping @Sendable () async -> Result<Value, E>?
    ) async throws(E) -> Value {
        try await withTaskGroup(of: Result<Value, E>?.self) { group in
            group.addTask(name: "work") { do throws(E) { return .success(try await work()) } catch { return .failure(error) } }
            group.addTask(name: "rival") { await rival() }
            defer { group.cancelAll() }
            for await case let finished? in group { return finished }
            preconditionFailure("Task group ended without a work outcome")
        }.get()
    }
}

extension Collection where Element: Sendable {
    package func concurrentMap<Output: Sendable>(_ transform: @escaping @Sendable (Element) async -> Output) async -> [Output] {
        await withTaskGroup(of: (Int, Output).self) { group in
            enumerated().forEach { offset, element in group.addTask { (offset, await transform(element)) } }
            return await group.reduce(into: [Output?](repeating: nil, count: count)) { ordered, finished in ordered[finished.0] = finished.1 }.compactMap(\.self)
        }
    }
}
