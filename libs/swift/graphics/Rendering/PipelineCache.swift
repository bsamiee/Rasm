internal import Containers
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package final class PipelineCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private enum Entry: Sendable {
        case compiling(Task<Result<Value, RenderingError>, Never>)
        case completed(Result<Value, RenderingError>)
    }

    private let entries: Mutex<BoundedCache<Key, Entry>>

    init(limit: Int? = nil) {
        entries = Mutex(
            BoundedCache(capacity: limit) { _, entry in
                switch entry {
                case .compiling: (cost: 1, pinned: true)
                case .completed: (cost: 1, pinned: false)
                }
            })
    }

    package func value(for key: Key, compile: @escaping @Sendable () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        switch entry(for: key, repeatingFailure: true, compile) {
        case .completed(let outcome): try outcome.get()
        case .compiling(let task): try await task.value.get()
        }
    }

    package func ready(for key: Key, compile: @escaping @Sendable () async throws(RenderingError) -> Value) throws(RenderingError) -> Value? {
        switch entry(for: key, repeatingFailure: false, compile) {
        case .completed(let outcome): return try outcome.get()
        case .compiling(let task):
            SubmissionWaits.current?.append { () async throws(RenderingError) in _ = try await task.value.get() }
            return nil
        }
    }

    private func entry(for key: Key, repeatingFailure: Bool, _ compile: @escaping @Sendable () async throws(RenderingError) -> Value) -> Entry {
        entries.withLock { cache in
            switch cache[key] {
            case .completed(.failure)? where repeatingFailure, nil:
                let task = Task {
                    let outcome = await Result(catching: compile)
                    entries.withLock { $0[key] = .completed(outcome) }
                    return outcome
                }
                cache[key] = .compiling(task)
                return .compiling(task)
            case let entry?: return entry
            }
        }
    }
}
