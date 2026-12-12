private import Dispatch
private import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class BlockingSlot<Value: Sendable>: Sendable {
    // --- [STATE]

    private enum State {
        case pending
        case delivered(Value)
        case consumed
    }

    private let ready = DispatchSemaphore(value: 0)
    private let state = Mutex<State>(.pending)

    private init() {}

    // --- [DELIVERY]

    @available(*, noasync, message: "Use a Swift continuation from asynchronous code") package static func wait(_ start: (_ deliver: @escaping @Sendable (Value) -> Void) -> Void) -> Value {
        let slot = BlockingSlot<Value>()
        start(slot.deliver)
        slot.ready.wait()
        return slot.state.withLock { held in
            switch exchange(&held, with: .consumed) {
            case .delivered(let value): value
            case .pending, .consumed: preconditionFailure("The callback signaled without delivering a value")
            }
        }
    }

    private func deliver(_ delivered: Value) {
        let signal = state.withLock { held -> DispatchSemaphore? in
            switch held {
            case .pending:
                held = .delivered(delivered)
                return ready
            case .delivered, .consumed: return nil
            }
        }
        _ = signal?.signal()
    }
}
