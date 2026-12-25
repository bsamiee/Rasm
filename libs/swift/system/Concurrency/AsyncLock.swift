private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class AsyncLock<Key: Hashable & Sendable>: Sendable {
    private let queues = Mutex<[Key?: [Deferred<Void, Never>]]>([:])
    private let width: Int

    public init(keyedBy _: Key.Type = Never.self, width: Int = 1) {
        precondition(width > 0, "A lock admits at least one holder")
        self.width = width
    }

    public func withLock<Value, Failure: CancellableError>(for key: Key, _ body: () async throws(Failure) -> Value) async throws(Failure) -> Value { try await inTurn(on: key, body) }

    public func withLock<Value, Failure: CancellableError>(_ body: () async throws(Failure) -> Value) async throws(Failure) -> Value where Key == Never { try await inTurn(on: nil, body) }

    private func inTurn<Value, Failure: CancellableError>(on key: Key?, _ body: () async throws(Failure) -> Value) async throws(Failure) -> Value {
        let turn = Deferred<Void, Never>()
        advance(key) { queue in queue.append(turn) }
        defer { advance(key) { queue in queue.removeAll { queued in queued === turn } } }
        _ = await turn.outcome()
        try Failure.checkCancellation()
        return try await body()
    }

    private func advance(_ key: Key?, _ change: (inout [Deferred<Void, Never>]) -> Void) {
        let holders = queues.withLock { held in
            change(&held[key, default: []])
            let holders = Array(held[key, default: []].prefix(width))
            held[key] = holders.isEmpty ? nil : held[key]
            return holders
        }
        holders.forEach { holder in holder.resolve() }
    }
}
