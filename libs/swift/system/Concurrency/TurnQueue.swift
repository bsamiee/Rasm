import Foundation
import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class TurnQueue<Key: Hashable & Sendable>: Sendable {
    // --- [STATE]

    private typealias Waiter = CheckedContinuation<Result<Void, CancellationError>, Never>

    private struct State {
        var active: Set<Key> = []
        var waiters: [Key: [(id: UUID, continuation: Waiter)]] = [:]
    }

    private let state = Mutex(State())

    package init() {}

    deinit {
        let pending: [Waiter] = state.withLock { held in
            let entries = held.waiters.values.flatMap { entries in entries.map(\.continuation) }
            held.waiters.removeAll()
            return entries
        }
        for continuation in pending { continuation.resume(returning: .failure(CancellationError())) }
    }

    // --- [EXECUTION]

    package func perform<Value>(
        for key: Key,
        shield: Bool = false,
        _ operation: () async throws -> Value,
    ) async throws -> Value {
        try await acquire(for: key)
        defer { release(for: key) }
        try Task.checkCancellation()
        return if shield {
            try await withTaskCancellationShield { try await operation() }
        } else {
            try await operation()
        }
    }

    package func perform<Value, Failure: Error>(
        for key: Key,
        cancelled: Failure,
        _ operation: () async throws(Failure) -> Value,
    ) async throws(Failure) -> Value {
        do throws(CancellationError) {
            try await acquire(for: key)
        } catch {
            throw cancelled
        }
        defer { release(for: key) }
        guard !Task.isCancelled else { throw cancelled }
        return try await operation()
    }

    package func wait(for key: Key) async throws(CancellationError) {
        try await acquire(for: key)
        release(for: key)
    }

    private func acquire(for key: Key) async throws(CancellationError) {
        guard !Task.isCancelled else { throw CancellationError() }
        let id = UUID()
        let outcome: Result<Void, CancellationError> = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: Waiter) in
                let immediate: Result<Void, CancellationError>? = state.withLock { held in
                    guard !Task.isCancelled else { return .failure(CancellationError()) }
                    guard held.active.contains(key) else {
                        held.active.insert(key)
                        return .success(())
                    }
                    held.waiters[key, default: []].append((id, continuation))
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            let pending: Waiter? = self.state.withLock { held in
                guard var queue = held.waiters[key], let index = queue.firstIndex(where: { entry in entry.id == id }) else { return nil }
                let removed = queue.remove(at: index)
                held.waiters[key] = queue.isEmpty ? nil : queue
                return removed.continuation
            }
            pending?.resume(returning: .failure(CancellationError()))
        }
        try outcome.get()
    }

    private func release(for key: Key) {
        let next: Waiter? = state.withLock { held in
            guard var queue = held.waiters[key], !queue.isEmpty else {
                held.active.remove(key)
                return nil
            }
            let first = queue.removeFirst()
            held.waiters[key] = queue.isEmpty ? nil : queue
            return first.continuation
        }
        next?.resume(returning: .success(()))
    }
}
