private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class SharedTasks<Key: Hashable & Sendable, Value: Sendable, Failure: Error>: Sendable {
    private struct Run: Sendable {
        let outcome = Deferred<Value, Failure>()
        var priority = Task.currentPriority
        var task: Task<Void, Never>?
        var waiters = 0

        mutating func join() -> Self {
            waiters += 1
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
        let run = runs.withLock { held in held[key, default: Run()].join() }
        @Sendable func promote(_ priority: TaskPriority) {
            runs.withLock { held -> Task<Void, Never>? in
                switch held[key] {
                case let active? where active.outcome === run.outcome:
                    held[key]?.priority = max(priority, active.priority)
                    return active.task
                default: return nil
                }
            }?.escalatePriority(to: priority)
        }
        return await withTaskCancellationHandler {
            await withTaskPriorityEscalationHandler {
                promote(Task.currentPriority)
                switch run.waiters {
                case 1 where runs.withLock({ held in held[key]?.outcome === run.outcome }): start(key, run.outcome, work)
                default: ()
                }
                return await run.outcome.outcome()
            } onPriorityEscalated: { _, priority in
                promote(priority)
            }
        } onCancel: {
            leave(key, run.outcome)
        }
    }

    private func start(_ key: Key, _ outcome: Deferred<Value, Failure>, _ work: @escaping @Sendable () async throws(Failure) -> Value) {
        let installed = Deferred<Void, Never>()
        let task = Task {
            switch await installed.outcome() {
            case .some where !Task.isCancelled:
                let result = await Result(catching: work)
                let finished = runs.withLock { held in held[key]?.outcome === outcome ? held.removeValue(forKey: key) : nil }
                outcome.resolve(with: result)
                extendLifetime(finished)
            default: return
            }
        }
        let priority = runs.withLock { held -> TaskPriority? in
            switch held[key] {
            case let active? where active.outcome === outcome:
                held[key]?.task = task
                return active.priority
            default: return nil
            }
        }
        switch priority {
        case nil: task.cancel()
        case let priority?:
            task.escalatePriority(to: priority)
            installed.resolve()
        }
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
