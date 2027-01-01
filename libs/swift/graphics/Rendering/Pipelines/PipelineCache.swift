internal import Concurrency
internal import Containers
internal import Encoding
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class PipelineCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private final class Compilation: Sendable {
        private let producer = Mutex<(task: Task<Void, Never>?, priority: TaskPriority)>((nil, Task.currentPriority))
        let answer = Deferred<Value, RenderingError>()

        func promote(to priority: TaskPriority, installing task: Task<Void, Never>? = nil) {
            let (running, requested) = producer.withLock { held in
                held = (task ?? held.task, max(priority, held.priority))
                return held
            }
            running?.escalatePriority(to: requested)
        }

        func value() async throws(RenderingError) -> Value {
            try await withTaskPriorityEscalationHandler { () async throws(RenderingError) in
                promote(to: Task.currentPriority)
                return try await answer.value()
            } onPriorityEscalated: { _, priority in
                self.promote(to: priority)
            }
        }
    }

    private enum Entry: Sendable {
        case compiling(Compilation)
        case completed(Result<Value, RenderingError>)
    }

    private struct State {
        var active: [Key: Compilation] = [:]
        var values: BoundedCache<Key, Value>
        var failures: BoundedCache<Key, RenderingError>

        mutating func entry(for key: Key, retry: Bool) -> Entry? {
            values[key].map { .completed(.success($0)) } ?? active[key].map(Entry.compiling) ?? (retry ? nil : failures[key].map { .completed(.failure($0)) })
        }

        mutating func finish(_ key: Key, with outcome: Result<Value, RenderingError>) -> (Compilation?, [(key: Key, value: Value)], [(key: Key, value: RenderingError)]) {
            let finished = active.removeValue(forKey: key)
            return switch outcome {
            case .success(let value): (finished, values.insert(value, forKey: key).displaced, [])
            case .failure(let error): (finished, [], failures.insert(error, forKey: key).displaced)
            }
        }
    }

    private let state: Mutex<State>

    init(limit: Int? = nil) { state = Mutex(State(values: BoundedCache(capacity: limit), failures: BoundedCache(capacity: max(1, limit ?? 1)))) }

    func value(
        for key: Key, admitting require: (Key) throws(RenderingError) -> Void = { _ in }, compile: @escaping @Sendable () async throws(RenderingError) -> Value
    ) async throws(RenderingError) -> Value {
        switch try entry(for: key, retry: true, admitting: require, compile) {
        case .completed(let outcome): try outcome.get()
        case .compiling(let work): try await work.value()
        }
    }

    func ready(
        for key: Key, requiring requirement: RenderingError.Requirement? = nil, admitting require: (Key) throws(RenderingError) -> Void = { _ in },
        compile: @escaping @Sendable () async throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value? {
        let waits = SubmissionWaits.current
        switch waits?.found(lookup(key), as: Value.self) {
        case let value?: return value
        case nil:
            switch try entry(for: key, retry: false, admitting: require, compile) {
            case .completed(let outcome): return try outcome.get()
            case .compiling(let work):
                work.promote(to: Task.currentPriority)
                return waits?.ready(lookup(key), requiring: requirement, work.value)
            }
        }
    }

    func prepared(
        for key: Key, requiring requirement: RenderingError.Requirement, admitting require: (Key) throws(RenderingError) -> Void = { _ in },
        compile: @escaping @Sendable () async throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value { try RenderingError.require(ready(for: key, requiring: requirement, admitting: require, compile: compile), or: .unmet(requirement)) }

    private func lookup(_ key: Key) -> SubmissionWaits.Lookup { SubmissionWaits.Lookup(key, from: self, as: Value.self) }

    private func entry(
        for key: Key, retry: Bool, admitting require: (Key) throws(RenderingError) -> Void, _ compile: @escaping @Sendable () async throws(RenderingError) -> Value
    ) throws(RenderingError) -> Entry {
        switch state.withLock({ $0.entry(for: key, retry: retry) }) {
        case let entry?: return entry
        case nil: try require(key)
        }
        let work = Compilation()
        let (entry, displaced) = state.withLock { held -> (Entry?, (key: Key, value: RenderingError)?) in
            switch held.entry(for: key, retry: retry) {
            case let entry?: return (entry, nil)
            case nil:
                held.active[key] = work
                return (nil, held.failures.removeEntry(forKey: key))
            }
        }
        extendLifetime(displaced)
        switch entry {
        case let entry?: return entry
        case nil:
            let task = Task { [lookup = lookup(key), answer = work.answer] in
                let outcome = await SubmissionWaits.producing(lookup, compile)
                let displaced = state.withLock { $0.finish(key, with: outcome) }
                answer.resolve(with: outcome)
                extendLifetime(displaced)
            }
            work.promote(to: Task.currentPriority, installing: task)
            return .compiling(work)
        }
    }
}
