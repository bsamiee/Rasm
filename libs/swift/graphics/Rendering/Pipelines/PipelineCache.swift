internal import Concurrency
internal import Containers
internal import Encoding
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class PipelineCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private enum Entry: Sendable {
        case compiling(Deferred<Value, RenderingError>)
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

    func value(for key: Key, compile: @escaping @Sendable () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        switch entry(for: key, repeatingFailure: true, compile) {
        case .completed(let outcome): try outcome.get()
        case .compiling(let answer): try await answer.value()
        }
    }

    func ready(for key: Key, requiring requirement: RenderingError.Requirement? = nil, compile: @escaping @Sendable () async throws(RenderingError) -> Value) throws(RenderingError) -> Value? {
        let waits = SubmissionWaits.current
        let lookup = lookup(key)
        switch waits?.found(lookup, as: Value.self) {
        case let value?: return value
        case nil:
            return switch entry(for: key, repeatingFailure: false, compile) {
            case .completed(let outcome): try outcome.get()
            case .compiling(let answer): waits?.ready(lookup, requiring: requirement) { () async throws(RenderingError) in try await answer.value() }
            }
        }
    }

    func prepared(for key: Key, requiring requirement: RenderingError.Requirement, compile: @escaping @Sendable () async throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try RenderingError.require(ready(for: key, requiring: requirement, compile: compile), or: .unmet(requirement))
    }

    private func lookup(_ key: Key) -> SubmissionWaits.Lookup { SubmissionWaits.Lookup(key, from: self, as: Value.self) }

    private func entry(for key: Key, repeatingFailure: Bool, _ compile: @escaping @Sendable () async throws(RenderingError) -> Value) -> Entry {
        let (entry, started, displaced) = entries.withLock { cache -> (Entry, Deferred<Value, RenderingError>?, [(key: Key, value: Entry)]) in
            switch cache[key] {
            case .completed(.failure)? where repeatingFailure, nil:
                let answer = Deferred<Value, RenderingError>()
                return (.compiling(answer), answer, cache.insert(.compiling(answer), forKey: key).displaced)
            case let entry?: return (entry, nil, [])
            }
        }
        started.map { answer in
            _ = Task { [lookup = lookup(key)] in
                let outcome = await SubmissionWaits.producing(lookup, compile)
                let displaced = entries.withLock { cache in cache.insert(.completed(outcome), forKey: key).displaced }
                answer.resolve(with: outcome)
                extendLifetime(displaced)
            }
        }
        extendLifetime(displaced)
        return entry
    }
}
