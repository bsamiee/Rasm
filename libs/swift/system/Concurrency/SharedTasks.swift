private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class SharedTasks<Key: Hashable & Sendable, Value: Sendable, Failure: Error>: Sendable {
    private struct Run: Sendable {
        let outcome: Deferred<Value, Failure>
        let task: Task<Void, Never>
        var start: Deferred<Void, Never>?
        var waiters = 0

        mutating func join() -> Self {
            waiters += 1
            defer { start = nil }
            return self
        }
    }

    private let runs = Mutex<[Key: Run]>([:])

    public init() {}

    public func outcome(for key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) async -> Result<Value, Failure>? { await Task.isCancelled ? nil : join(key, work) }

    public func value(for key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) async throws(Failure) -> Value where Failure: CancellableError {
        try await (outcome(for: key, work) ?? .failure(.cancelled)).get()
    }

    private func join(_ key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) async -> Result<Value, Failure>? {
        let run = runs.withLock { held in held[key, default: prepare(key, work)].join() }
        return await withTaskCancellationHandler {
            await withTaskPriorityEscalationHandler {
                run.task.escalatePriority(to: Task.currentPriority)
                run.start?.resolve()
                return await run.outcome.outcome()
            } onPriorityEscalated: { _, priority in
                run.task.escalatePriority(to: priority)
            }
        } onCancel: {
            runs.withLock { held -> Run? in
                switch held[key] {
                case let active? where active.outcome === run.outcome:
                    held[key]?.waiters -= 1
                    return active.waiters == 1 ? held.removeValue(forKey: key) : nil
                default: return nil
                }
            }?.task.cancel()
        }
    }

    private func prepare(_ key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) -> Run {
        let start = Deferred<Void, Never>()
        let outcome = Deferred<Value, Failure>()
        let task = Task.immediate {
            _ = await start.wait()
            switch Task.isCancelled ? nil : await Result(catching: work) {
            case let result?:
                let finished = runs.withLock { held in held[key]?.outcome === outcome ? held.removeValue(forKey: key) : nil }
                outcome.resolve(with: result)
                extendLifetime(finished)
            case nil: break
            }
        }
        return Run(outcome: outcome, task: task, start: start)
    }
}
