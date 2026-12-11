private import DequeModule
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package enum CancellationPolicy: Sendable {
    case propagate
    case shield
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class TurnQueue<Key: Hashable & Sendable>: Sendable {
    // --- [STATE]

    private let state = Mutex<[Key: Deque<ContinuationSlot<Void, CancellationError>>]>([:])

    package init() {}

    deinit {
        let pending = state.withLock { held in exchange(&held, with: [:]) }
        for slot in pending.values.joined() {
            slot.cancel(throwing: CancellationError())
        }
    }

    // --- [EXECUTION]

    package func perform<Value>(
        for key: Key,
        cancellation: CancellationPolicy = .propagate,
        _ operation: () async throws -> Value,
    ) async throws -> Value {
        try await perform(for: key, cancelled: CancellationError() as any Error, cancellation: cancellation, operation)
    }

    package func perform<Value, Failure: Error>(
        for key: Key,
        cancelled: Failure,
        cancellation: CancellationPolicy = .propagate,
        _ operation: () async throws(Failure) -> Value,
    ) async throws(Failure) -> Value {
        do throws(CancellationError) {
            try await acquire(for: key)
        } catch {
            throw cancelled
        }
        defer { release(for: key) }
        guard !Task.isCancelled else { throw cancelled }
        return switch cancellation {
            case .propagate: try await operation()
            case .shield: try await withTaskCancellationShield(operation: operation)
        }
    }

    package func wait(for key: Key) async throws(CancellationError) {
        try await acquire(for: key)
        release(for: key)
    }

    private func acquire(for key: Key) async throws(CancellationError) {
        guard !Task.isCancelled else { throw CancellationError() }
        let slot = ContinuationSlot<Void, CancellationError>()
        try await withTaskCancellationHandler { () async throws(CancellationError) in
            try await withContinuation(of: Void.self, throwing: CancellationError.self) { continuation in
                var incoming: Continuation<Void, CancellationError>? = continuation
                let outcome: Result<Void, CancellationError>? = state.withLock { held in
                    switch held.index(forKey: key) {
                        case nil:
                            guard !slot.isCancelled else { return .failure(CancellationError()) }
                            held[key] = []
                            return .success(())
                        case let index?:
                            guard slot.install(&incoming) else { return .failure(CancellationError()) }
                            while held.values[index].first?.isCancelled == true { _ = held.values[index].popFirst() }
                            held.values[index].append(slot)
                            return nil
                    }
                }
                if let outcome { incoming.take()?.resume(with: outcome) }
            }
        } onCancel: {
            slot.cancel(throwing: CancellationError())
        }
    }

    private func release(for key: Key) {
        let next = state.withLock { held -> Continuation<Void, CancellationError>? in
            guard let index = held.index(forKey: key) else { return nil }
            while let slot = held.values[index].popFirst() {
                if let continuation = slot.take() { return continuation }
            }
            held.remove(at: index)
            return nil
        }
        next?.resume()
    }
}
