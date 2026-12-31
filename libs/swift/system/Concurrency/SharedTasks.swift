private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class SharedTasks<Key: Hashable & Sendable, Value: Sendable, Failure: Error>: Sendable {
    private struct Run: Sendable {
        let outcome: Deferred<Value, Failure>
        let task: Task<Void, Never>
        var waiters = 0

        mutating func join() -> Self {
            waiters += 1
            return self
        }
    }

    private let runs = Mutex<[Key: Run]>([:])

    public init() {}

    public func outcome(for key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) async -> Result<Value, Failure>? {
        await Task.isCancelled ? nil : join(key, work)
    }

    public func value(for key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) async throws(Failure) -> Value where Failure: CancellableError {
        try await (outcome(for: key, work) ?? .failure(.cancelled)).get()
    }

    private func join(_ key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) async -> Result<Value, Failure>? {
        let run = runs.withLock { held in held[key, default: start(key, work)].join() }
        return await withTaskCancellationHandler {
            await withTaskPriorityEscalationHandler {
                run.task.escalatePriority(to: Task.currentPriority)
                return await run.outcome.outcome()
            } onPriorityEscalated: { _, priority in
                run.task.escalatePriority(to: priority)
            }
        } onCancel: {
            leave(key, run.outcome)
        }
    }

    private func start(_ key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) -> Run {
        let outcome = Deferred<Value, Failure>()
        let task = Task {
            let result = await Result(catching: work)
            let finished = runs.withLock { held in held[key]?.outcome === outcome ? held.removeValue(forKey: key) : nil }
            outcome.resolve(with: result)
            extendLifetime(finished)
        }
        return Run(outcome: outcome, task: task)
    }

    private func leave(_ key: Key, _ outcome: Deferred<Value, Failure>) {
        runs.withLock { held -> Task<Void, Never>? in
            switch held[key] {
            case let run? where run.outcome === outcome:
                held[key]?.waiters -= 1
                return run.waiters > 1 ? nil : held.removeValue(forKey: key)?.task
            default: return nil
            }
        }?.cancel()
    }
}
