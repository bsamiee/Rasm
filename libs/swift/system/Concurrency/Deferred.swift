import Foundation
import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class Deferred<Value: Sendable>: Sendable {
    // --- [STATE]

    private typealias Waiter = CheckedContinuation<Result<Value, CancellationError>, Never>

    private enum State {
        case pending([(id: UUID, continuation: Waiter)])
        case resolved(Value)
    }

    private let state = Mutex<State>(.pending([]))

    package init() {}

    deinit {
        let waiters: [Waiter] = state.withLock { held in
            switch held {
                case .pending(let entries):
                    held = .pending([])
                    return entries.map(\.continuation)
                case .resolved:
                    return []
            }
        }
        for continuation in waiters { continuation.resume(returning: .failure(CancellationError())) }
    }

    // --- [LIFECYCLE]

    @discardableResult
    package func resolve(_ value: Value) -> Bool {
        let outcome: (resolved: Bool, waiters: [Waiter]) = state.withLock { held in
            switch held {
                case .pending(let entries):
                    held = .resolved(value)
                    return (true, entries.map(\.continuation))
                case .resolved:
                    return (false, [])
            }
        }
        for continuation in outcome.waiters { continuation.resume(returning: .success(value)) }
        return outcome.resolved
    }

    package func wait() async throws(CancellationError) -> Value {
        guard !Task.isCancelled else { throw CancellationError() }
        let id = UUID()
        let outcome: Result<Value, CancellationError> = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: Waiter) in
                let immediate: Result<Value, CancellationError>? = state.withLock { held in
                    guard !Task.isCancelled else { return .failure(CancellationError()) }
                    switch held {
                        case .resolved(let value):
                            return .success(value)
                        case .pending(var entries):
                            entries.append((id, continuation))
                            held = .pending(entries)
                            return nil
                    }
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            let pending: Waiter? = self.state.withLock { held in
                guard case .pending(var entries) = held, let index = entries.firstIndex(where: { entry in entry.id == id }) else { return nil }
                let removed = entries.remove(at: index)
                held = .pending(entries)
                return removed.continuation
            }
            pending?.resume(returning: .failure(CancellationError()))
        }
        return try outcome.get()
    }
}
