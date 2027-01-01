private import DequeModule
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class AsyncLock<Key: Hashable & Sendable>: Sendable {
    private struct Queue: Sendable {
        private(set) var holders = 0
        private var pending: Deque<Deferred<Void, CancellationError>> = []

        mutating func enter(width: Int) -> Bool {
            let admitted = holders < width
            holders += admitted ? 1 : 0
            return admitted
        }

        mutating func enqueue() -> Deferred<Void, CancellationError> {
            let turn = Deferred<Void, CancellationError>()
            pending.append(turn)
            return turn
        }

        mutating func leave(withdrawing turn: Deferred<Void, CancellationError>?) -> Deferred<Void, CancellationError>? {
            switch turn {
            case let turn?: return pending.firstIndex { $0 === turn }.map { pending.remove(at: $0) }
            case nil:
                let next = pending.popFirst()
                holders -= next == nil ? 1 : 0
                return next
            }
        }
    }

    private struct Queues: Sendable {
        private var single = Queue()
        private var keyed: [Key: Queue] = [:]

        mutating func withQueue<Output>(_ key: Key?, _ body: (inout Queue) -> Output) -> Output {
            switch key {
            case nil: body(&single)
            case let key?: body(&keyed[key, default: Queue()])
            }
        }

        mutating func leave(_ key: Key?, withdrawing turn: Deferred<Void, CancellationError>?) -> (next: Deferred<Void, CancellationError>?, retired: Key?) {
            switch key {
            case nil: (single.leave(withdrawing: turn), nil)
            case let key?:
                keyed.index(forKey: key).map { index in
                    let next = keyed.values[index].leave(withdrawing: turn)
                    return (next, keyed.values[index].holders == 0 ? keyed.remove(at: index).key : nil)
                } ?? (nil, nil)
            }
        }
    }

    private let queues = Mutex(Queues())
    private let width: Int

    public init(keyedBy _: Key.Type = Never.self, width: Int = 1) {
        precondition(width > 0, "A lock admits at least one holder")
        self.width = width
    }

    public func withLock<Value: ~Copyable, Failure: CancellableError>(for key: Key, _ body: () async throws(Failure) -> Value) async throws(Failure) -> Value { try await inTurn(on: key, body) }

    public func withLock<Value: ~Copyable>(for key: Key, _ body: () async -> Value) async throws(CancellationError) -> Value {
        try await inTurn(on: key) { () async throws(CancellationError) in await body() }
    }

    public func withLock<Value: ~Copyable, Failure: CancellableError>(_ body: () async throws(Failure) -> Value) async throws(Failure) -> Value where Key == Never { try await inTurn(on: nil, body) }

    public func withLock<Value: ~Copyable>(_ body: () async -> Value) async throws(CancellationError) -> Value where Key == Never {
        try await inTurn(on: nil) { () async throws(CancellationError) in await body() }
    }

    public func withLockIfAvailable<Value: ~Copyable, Failure: Error>(for key: Key, _ body: () throws(Failure) -> Value) throws(Failure) -> Value? { try attempt(key, body) }

    public func withLockIfAvailable<Value: ~Copyable, Failure: Error>(_ body: () throws(Failure) -> Value) throws(Failure) -> Value? where Key == Never { try attempt(nil, body) }

    private func inTurn<Value: ~Copyable, Failure: CancellableError>(on key: Key?, _ body: () async throws(Failure) -> Value) async throws(Failure) -> Value {
        try Failure.checkCancellation()
        let pending = queues.withLock { held in held.withQueue(key) { $0.enter(width: width) ? nil : $0.enqueue() } }
        switch pending {
        case let turn?:
            let grant = await withTaskCancellationHandler {
                await turn.wait()
            } onCancel: {
                leave(key, withdrawing: turn)
            }
            try grant.mapError { _ in Failure.cancelled }.get()
        case nil: break
        }
        defer { leave(key) }
        try Failure.checkCancellation()
        return try await body()
    }

    private func attempt<Value: ~Copyable, Failure: Error>(_ key: Key?, _ body: () throws(Failure) -> Value) throws(Failure) -> Value? {
        guard queues.withLock({ held in held.withQueue(key) { $0.enter(width: width) } }) else { return nil }
        defer { leave(key) }
        return try body()
    }

    private func leave(_ key: Key?, withdrawing turn: Deferred<Void, CancellationError>? = nil) {
        let (next, retired) = queues.withLock { $0.leave(key, withdrawing: turn) }
        next?.resolve(with: turn == nil ? .success(()) : .failure(.cancelled))
        extendLifetime(retired)
    }
}
