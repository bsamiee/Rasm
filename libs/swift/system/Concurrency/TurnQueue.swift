private import DequeModule
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum CancellationPolicy: Sendable {
    case propagate
    case shield
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class TurnQueue<Key: Hashable & Sendable>: Sendable {
    // --- [STATE]

    private let state = Mutex<[Key: Deque<ContinuationSlot<Void, CancellationError>>]>([:])

    public init() {}

    // --- [EXECUTION]

    public func perform<Value>(for key: Key, cancellation: CancellationPolicy = .propagate, _ operation: () async throws(CancellationError) -> Value) async throws(CancellationError) -> Value {
        try await perform(for: key, cancelled: CancellationError(), cancellation: cancellation, operation)
    }

    public func perform<Value, Failure: Error>(
        for key: Key, cancelled: Failure, cancellation: CancellationPolicy = .propagate, _ operation: () async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        do throws(CancellationError) { try await acquire(for: key) } catch { throw cancelled }
        defer { release(for: key) }
        do { try Task.checkCancellation() } catch { throw cancelled }
        return switch cancellation {
        case .propagate: try await operation()
        case .shield: try await withTaskCancellationShield(operation: operation)
        }
    }

    public func wait(for key: Key) async throws(CancellationError) { try await perform(for: key) {} }

    // --- [ADMISSION]

    private func acquire(for key: Key) async throws(CancellationError) {
        do { try Task.checkCancellation() } catch { throw CancellationError() }
        let queued = state.withLock { held -> ContinuationSlot<Void, CancellationError>? in
            switch held.index(forKey: key) {
            case let index?:
                let waiter = ContinuationSlot<Void, CancellationError>()
                held.values[index].append(waiter)
                return waiter
            case nil:
                held[key] = []
                return nil
            }
        }
        switch queued {
        case nil: ()
        case let waiter?:
            try await withTaskCancellationHandler { () async throws(CancellationError) in
                try await waiter.wait()
            } onCancel: {
                let removed = self.state.withLock { held in held.index(forKey: key).flatMap { index in held.values[index].firstIndex { $0 === waiter }.map { held.values[index].remove(at: $0) } } }
                removed?.resolve(.failure(CancellationError()))
            }
        }
    }

    private func release(for key: Key) {
        let next = state.withLock { held in
            held.index(forKey: key).flatMap { index -> ContinuationSlot<Void, CancellationError>? in
                switch held.values[index].popFirst() {
                case let next?: return next
                case nil:
                    held.remove(at: index)
                    return nil
                }
            }
        }
        next?.resolve(.success(()))
    }
}
