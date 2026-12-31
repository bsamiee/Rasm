private import DequeModule
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class AsyncLock<Key: Hashable & Sendable>: Sendable {
    private struct Queue: Sendable {
        private(set) var holders = 0
        private var waiting: Deque<Deferred<Void, Never>> = []

        mutating func enter(width: Int) -> Deferred<Void, Never>? {
            switch holders {
            case ..<width:
                holders += 1
                return nil
            default:
                let turn = Deferred<Void, Never>()
                waiting.append(turn)
                return turn
            }
        }

        mutating func enterIfAvailable(width: Int) -> Bool {
            defer { holders = min(holders + 1, width) }
            return holders < width
        }

        mutating func leave(withdrawing turn: Deferred<Void, Never>?) -> Deferred<Void, Never>? {
            switch turn.flatMap({ turn in waiting.firstIndex { waiter in waiter === turn } }) {
            case let index?:
                waiting.remove(at: index)
                return nil
            case nil:
                let next = waiting.popFirst()
                holders -= next == nil ? 1 : 0
                return next
            }
        }
    }

    private let queues = Mutex<[Key?: Queue]>([:])
    private let width: Int

    public init(keyedBy _: Key.Type = Never.self, width: Int = 1) {
        precondition(width > 0, "A lock admits at least one holder")
        self.width = width
    }

    public func withLock<Value: ~Copyable, Failure: CancellableError>(for key: Key, _ body: () async throws(Failure) -> Value) async throws(Failure) -> Value {
        try await inTurn(on: key, body)
    }

    public func withLock<Value: ~Copyable>(for key: Key, _ body: () async -> Value) async throws(CancellationError) -> Value {
        try await inTurn(on: key) { () async throws(CancellationError) in await body() }
    }

    public func withLock<Value: ~Copyable, Failure: CancellableError>(_ body: () async throws(Failure) -> Value) async throws(Failure) -> Value where Key == Never {
        try await inTurn(on: nil, body)
    }

    public func withLock<Value: ~Copyable>(_ body: () async -> Value) async throws(CancellationError) -> Value where Key == Never {
        try await inTurn(on: nil) { () async throws(CancellationError) in await body() }
    }

    public func withLockIfAvailable<Value: ~Copyable, Failure: Error>(for key: Key, _ body: () throws(Failure) -> Value) throws(Failure) -> Value? {
        try isEntered(key) ? leaving(key, after: body) : nil
    }

    public func withLockIfAvailable<Value: ~Copyable, Failure: Error>(_ body: () throws(Failure) -> Value) throws(Failure) -> Value? where Key == Never {
        try isEntered(nil) ? leaving(nil, after: body) : nil
    }

    // --- [TURNS]

    private func isEntered(_ key: Key?) -> Bool { queues.withLock { held in held[key, default: Queue()].enterIfAvailable(width: width) } }

    private func leaving<Value: ~Copyable, Failure: Error>(_ key: Key?, after body: () throws(Failure) -> Value) throws(Failure) -> Value {
        defer { leave(key, withdrawing: nil) }
        return try body()
    }

    private func inTurn<Value: ~Copyable, Failure: CancellableError>(on key: Key?, _ body: () async throws(Failure) -> Value) async throws(Failure) -> Value {
        try Failure.checkCancellation()
        let turn = queues.withLock { held in held[key, default: Queue()].enter(width: width) }
        let withdrawn = await turn?.outcome() == nil ? turn : nil
        defer { leave(key, withdrawing: withdrawn) }
        try Failure.checkCancellation()
        return try await body()
    }

    private func leave(_ key: Key?, withdrawing turn: Deferred<Void, Never>?) {
        queues.withLock { held in
            let next = held[key]?.leave(withdrawing: turn)
            held[key] = held[key]?.holders == 0 ? nil : held[key]
            return next
        }?.resolve()
    }
}
