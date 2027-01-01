private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class SharedTasks<Key: Hashable & Sendable, Value: Sendable, Failure: Error>: Sendable {
    private struct Run: Sendable {
        let answer: Deferred<Value, Failure>
        let start: Deferred<Void, Never>
        let task: Task<Void, Never>
        var readers = 0

        mutating func join() -> Self {
            readers += 1
            return self
        }
    }

    private let runs = Mutex<[Key: Run]>([:])

    public init() {}

    public func outcome(for key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) async -> Result<Value, Failure>? { await Task.isCancelled ? nil : join(key, work) }

    public func value(for key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) async throws(Failure) -> Value where Failure: CancellableError {
        try await (outcome(for: key, work) ?? .failure(.cancelled)).get()
    }

    public func value(for key: Key, _ work: @escaping @Sendable () async -> Value) async throws(CancellationError) -> Value where Failure == Never {
        switch await outcome(for: key, work) {
        case .success(let value)?: value
        case nil: throw .cancelled
        }
    }

    private func join(_ key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) async -> Result<Value, Failure>? {
        let run = runs.withLock { $0[key]?.join() } ?? prepare(key, work)
        return await withTaskCancellationHandler {
            await Task.withPriorityForwarded(to: run.task) {
                run.start.resolve()
                return await run.answer.outcome()
            }
        } onCancel: {
            remove(key, for: run.answer) { active in
                active.readers -= 1
                return active.readers == 0
            }?.value.task.cancel()
        }
    }

    private func prepare(_ key: Key, _ work: @escaping @Sendable () async throws(Failure) -> Value) -> Run {
        let start = Deferred<Void, Never>()
        let answer = Deferred<Value, Failure>()
        let task = Task {
            switch await start.outcome() {
            case nil: return
            case .some:
                let result = await Result(catching: work)
                let finished = remove(key, for: answer)
                answer.resolve(with: result)
                extendLifetime(finished)
            }
        }
        let run = runs.withLock { held in held[key, default: Run(answer: answer, start: start, task: task)].join() }
        (run.answer === answer ? nil : task)?.cancel()
        return run
    }

    private func remove(_ key: Key, for answer: Deferred<Value, Failure>, when retiring: (inout Run) -> Bool = { _ in true }) -> (key: Key, value: Run)? {
        runs.withLock { held in held.index(forKey: key).flatMap { index in held.values[index].answer === answer && retiring(&held.values[index]) ? held.remove(at: index) : nil } }
    }
}
