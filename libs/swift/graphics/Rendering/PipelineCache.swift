internal import Concurrency
internal import Containers
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class PipelineCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private enum Entry: Sendable {
        case compiling(Task<Result<Value, RenderingError>, Never>)
        case ready(Value)
        case failed(RenderingError)

        init(_ outcome: Result<Value, RenderingError>) {
            switch outcome {
            case .success(let value): self = .ready(value)
            case .failure(let error): self = .failed(error)
            }
        }
    }

    private let entries: Mutex<BoundedCache<Key, Entry>>

    init(limit: Int? = nil) { entries = Mutex(BoundedCache(capacity: limit)) }

    var keys: [Key] { entries.withLock { $0.keys } }

    func value(for key: Key, compile: @escaping @Sendable () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        switch entry(for: key, repeatingFailure: true, compile) {
        case .ready(let value): value
        case .failed(let error): throw error
        case .compiling(let task): try await task.value.get()
        }
    }

    func ready(for key: Key, compile: @escaping @Sendable () async throws(RenderingError) -> Value) throws(RenderingError) -> Value? {
        switch entry(for: key, repeatingFailure: false, compile) {
        case .ready(let value): return value
        case .failed(let error): throw error
        case .compiling(let task):
            PipelineWaits.current?.append { () async throws(RenderingError) in _ = try await task.value.get() }
            return nil
        }
    }

    private func entry(for key: Key, repeatingFailure: Bool, _ compile: @escaping @Sendable () async throws(RenderingError) -> Value) -> Entry {
        entries.withLock { cache in
            switch cache[key] {
            case let entry? where !(repeatingFailure && entry.isFailed): return entry
            case .some, nil:
                let task = Task {
                    let outcome = await Result(catching: compile)
                    entries.withLock { $0[key] = Entry(outcome) }
                    return outcome
                }
                cache[key] = .compiling(task)
                return .compiling(task)
            }
        }
    }
}

extension PipelineCache.Entry {
    fileprivate var isFailed: Bool {
        switch self {
        case .failed: true
        case .compiling, .ready: false
        }
    }
}

final class PipelineWaits: Sendable {
    @TaskLocal static var current: PipelineWaits?

    private let waits = Mutex<[@Sendable () async throws(RenderingError) -> Void]>([])

    func append(_ wait: @escaping @Sendable () async throws(RenderingError) -> Void) { waits.withLock { $0.append(wait) } }

    func collecting<Value>(_ body: () throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try Self.$current.withValue(self) { Result { () throws(RenderingError) in try body() } }.get()
    }

    static func retrying<Value>(_ body: (PipelineWaits) async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        let compiling = PipelineWaits()
        do throws(RenderingError) { return try await body(compiling) } catch .unmet(.preparedPipeline) where !compiling.waits.withLock(\.isEmpty) {
            _ = try await compiling.waits.withLock { $0 }.concurrentMap(maxConcurrent: 1) { wait async throws(RenderingError) in try await wait() }
            return try await retrying(body)
        }
    }
}
