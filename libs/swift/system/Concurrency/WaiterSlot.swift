private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

internal typealias WaiterSlot<Value: Sendable> = ContinuationSlot<Value, CancellationError>

// --- [SERVICES] ------------------------------------------------------------------------

internal final class ContinuationSlot<Value: Sendable, Failure: Error>: Sendable {
    private struct Entry: ~Copyable {
        var continuation: Continuation<Value, Failure>?
        var cancellation: Failure?
    }

    private let state = Mutex(Entry())

    var isCancelled: Bool { state.withLock { held in held.cancellation != nil } }

    func install(_ continuation: inout Continuation<Value, Failure>?) -> Bool {
        state.withLock { held in
            guard held.cancellation == nil else { return false }
            held.continuation = continuation.take()
            return true
        }
    }

    func cancel(throwing failure: Failure) {
        let pending = state.withLock { held in
            held.cancellation = failure
            return held.continuation.take()
        }
        pending?.resume(throwing: failure)
    }

    func take() -> Continuation<Value, Failure>? {
        state.withLock { held in held.continuation.take() }
    }
}
