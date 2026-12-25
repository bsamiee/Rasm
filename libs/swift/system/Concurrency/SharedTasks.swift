private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class SharedTasks<Key: Hashable & Sendable, Value: Sendable, Failure: Error>: Sendable {
    private struct Run: Sendable {
        let outcome: Deferred<Value, Failure>
        let task: Task<Void, Never>
        var waiters = 0
    }

    private let runs = Mutex<[Key: Run]>([:])

    public init() {}

    public func outcome(for key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) async -> Result<Value, Failure>? {
        switch Task.isCancelled {
        case true: return nil
        case false:
            let outcome = join(key, work)
            defer { leave(key, outcome) }
            return await outcome.outcome()
        }
    }

    public func value(for key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) async throws(Failure) -> Value where Failure: CancellableError {
        try await (outcome(for: key, work) ?? .failure(.cancelled)).get()
    }

    private func join(_ key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) -> Deferred<Value, Failure> {
        let run = runs.withLock { held in
            var run = held[key] ?? start(key, work)
            run.waiters += 1
            held[key] = run
            return run
        }
        run.task.escalatePriority(to: Task.currentPriority)
        return run.outcome
    }

    private func start(_ key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) -> Run {
        let outcome = Deferred<Value, Failure>()
        let task = Task {
            let result = await Result(catching: work)
            runs.withLock { held in held[key] = held[key]?.outcome === outcome ? nil : held[key] }
            outcome.resolve(with: result)
        }
        return Run(outcome: outcome, task: task)
    }

    private func leave(_ key: Key, _ outcome: Deferred<Value, Failure>) {
        let abandoned = runs.withLock { held -> Task<Void, Never>? in
            switch held[key] {
            case let run? where run.outcome === outcome:
                held[key]?.waiters -= 1
                return run.waiters > 1 ? nil : held.removeValue(forKey: key)?.task
            default: return nil
            }
        }
        abandoned?.cancel()
    }
}
