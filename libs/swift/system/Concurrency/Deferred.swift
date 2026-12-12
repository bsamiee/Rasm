private import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class Deferred<Value: Sendable>: Sendable {
    // --- [STATE]

    private enum State {
        case pending([ObjectIdentifier: ContinuationSlot<Value, CancellationError>])
        case resolved(Result<Value, CancellationError>)
    }

    private let state = Mutex<State>(.pending([:]))

    public init() {}

    // --- [RESOLUTION]

    @discardableResult public func resolve(_ value: Value) -> Bool { complete(.success(value)) }

    @discardableResult public func cancel() -> Bool { complete(.failure(CancellationError())) }

    private func complete(_ result: Result<Value, CancellationError>) -> Bool {
        let waiters = state.withLock { held -> [ObjectIdentifier: ContinuationSlot<Value, CancellationError>]? in
            switch exchange(&held, with: .resolved(result)) {
            case .pending(let entries): return entries
            case .resolved(let previous):
                held = .resolved(previous)
                return nil
            }
        }
        waiters?.values.forEach { waiter in waiter.resolve(result) }
        return waiters != nil
    }

    // --- [WAITING]

    private enum Wait {
        case registered(ContinuationSlot<Value, CancellationError>)
        case resolved(Result<Value, CancellationError>)
    }

    public func wait() async throws(CancellationError) -> Value {
        do { try Task.checkCancellation() } catch { throw CancellationError() }
        let registration = state.withLock { held -> Wait in
            switch exchange(&held, with: .pending([:])) {
            case .pending(var entries):
                let slot = ContinuationSlot<Value, CancellationError>()
                entries[ObjectIdentifier(slot)] = slot
                held = .pending(entries)
                return .registered(slot)
            case .resolved(let result):
                held = .resolved(result)
                return .resolved(result)
            }
        }
        return switch registration {
        case .resolved(let result): try result.get()
        case .registered(let slot):
            try await withTaskCancellationHandler { () async throws(CancellationError) in
                try await slot.wait()
            } onCancel: {
                self.cancelWaiter(ObjectIdentifier(slot))
            }
        }
    }

    private func cancelWaiter(_ id: ObjectIdentifier) {
        let waiting = state.withLock { held -> ContinuationSlot<Value, CancellationError>? in
            switch exchange(&held, with: .pending([:])) {
            case .pending(var entries):
                let cancelled = entries.removeValue(forKey: id)
                held = .pending(entries)
                return cancelled
            case .resolved(let result):
                held = .resolved(result)
                return nil
            }
        }
        waiting?.resolve(.failure(CancellationError()))
    }
}
