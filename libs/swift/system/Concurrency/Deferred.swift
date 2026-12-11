private import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class Deferred<Value: Sendable>: Sendable {
    // --- [STATE]

    private enum State {
        case pending([ObjectIdentifier: ContinuationSlot<Value, CancellationError>])
        case resolved(Value)
    }

    private let state = Mutex<State>(.pending([:]))

    package init() {}

    deinit {
        let waiters = state.withLock { held -> [ObjectIdentifier: ContinuationSlot<Value, CancellationError>] in
            switch exchange(&held, with: .pending([:])) {
                case .pending(let entries):
                    return entries
                case .resolved(let value):
                    held = .resolved(value)
                    return [:]
            }
        }
        waiters.values.forEach { slot in slot.cancel(throwing: CancellationError()) }
    }

    // --- [LIFECYCLE]

    @discardableResult
    package func resolve(_ value: Value) -> Bool {
        let waiters = state.withLock { held -> [ObjectIdentifier: ContinuationSlot<Value, CancellationError>]? in
            switch exchange(&held, with: .pending([:])) {
                case .pending(let entries):
                    held = .resolved(value)
                    return entries
                case .resolved(let previous):
                    held = .resolved(previous)
                    return nil
            }
        }
        waiters?.values.forEach { slot in slot.take()?.resume(returning: value) }
        return waiters != nil
    }

    package func wait() async throws(CancellationError) -> Value {
        guard !Task.isCancelled else { throw CancellationError() }
        let slot = ContinuationSlot<Value, CancellationError>()
        let id = ObjectIdentifier(slot)
        return try await withTaskCancellationHandler { () async throws(CancellationError) -> Value in
            try await withContinuation(of: Value.self, throwing: CancellationError.self) { continuation in
                var incoming: Continuation<Value, CancellationError>? = continuation
                let outcome: Result<Value, CancellationError>? = state.withLock { held in
                    switch exchange(&held, with: .pending([:])) {
                        case .resolved(let value):
                            held = .resolved(value)
                            return .success(value)
                        case .pending(var entries):
                            let installed = slot.install(&incoming)
                            if installed { entries[id] = slot }
                            held = .pending(entries)
                            return installed ? nil : .failure(CancellationError())
                    }
                }
                if let outcome { incoming.take()?.resume(with: outcome) }
            }
        } onCancel: {
            self.state.withLock { held in
                switch exchange(&held, with: .pending([:])) {
                    case .pending(var entries):
                        entries.removeValue(forKey: id)
                        held = .pending(entries)
                    case .resolved(let value):
                        held = .resolved(value)
                }
            }
            slot.cancel(throwing: CancellationError())
        }
    }
}
