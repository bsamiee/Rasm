private import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class ContinuationSlot<Value: Sendable, Failure: Error>: Sendable {
    private enum State: ~Copyable {
        case pending(Continuation<Value, Failure>?)
        case ready(Result<Value, Failure>)
        case finished
    }

    private let state = Mutex<State>(.pending(nil))

    package init() {}

    package var isWaiting: Bool {
        state.withLock { held in
            switch held {
            case .pending(.some): true
            case .pending(nil): false
            case .ready: false
            case .finished: false
            }
        }
    }

    package func wait(start: () -> Void = {}) async throws(Failure) -> Value {
        try await withContinuation(of: Value.self, throwing: Failure.self) { continuation in
            var incoming = Optional.some(continuation)
            let outcome = state.withLock { held -> Result<Value, Failure>? in
                switch exchange(&held, with: .finished) {
                case .pending(nil):
                    held = .pending(incoming.take())
                    return nil
                case .ready(let result): return result
                case .pending(.some): preconditionFailure("The continuation is already waiting")
                case .finished: preconditionFailure("The continuation has already finished")
                }
            }
            switch outcome {
            case .some(let result): incoming.take()?.resume(with: result)
            case nil: start()
            }
        }
    }

    package func resolve(_ result: Result<Value, Failure>) {
        let continuation = state.withLock { held -> Continuation<Value, Failure>? in
            switch exchange(&held, with: .finished) {
            case .pending(nil):
                held = .ready(result)
                return nil
            case .pending(let continuation?): return continuation
            case .ready(let previous):
                held = .ready(previous)
                return nil
            case .finished: return nil
            }
        }
        continuation?.resume(with: result)
    }
}
