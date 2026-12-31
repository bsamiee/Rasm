internal import Concurrency
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class Revocable<Value: Sendable>: Sendable {
    private let state: Mutex<(value: Value?, uses: Int)>
    let drained = Deferred<Void, Never>()

    init(_ value: Value) { state = Mutex((value, 0)) }

    func revoke() { settle { $0.value = nil } }

    func use(_ body: (Value) -> Void) {
        let acquired = state.withLock { held in
            held.uses += held.value == nil ? 0 : 1
            return held.value
        }
        switch acquired {
        case let value?:
            defer { settle { $0.uses -= 1 } }
            body(value)
        case nil: ()
        }
    }

    private func settle(_ change: (inout (value: Value?, uses: Int)) -> Void) {
        let (previous, finished) = state.withLock { held in
            let previous = held.value
            change(&held)
            return (previous, held.value == nil && held.uses == 0 ? drained : nil)
        }
        extendLifetime(previous)
        finished?.resolve()
    }
}
