private import Dispatch
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Deferred<Success: Sendable, Failure: Error>: Sendable {
    private struct State {
        var outcome: Result<Success, Failure>?
        var nextID: UInt64 = 0
        var waiters: [UInt64: @Sendable (Result<Success, Failure>?) -> Void] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    public var isResolved: Bool { state.withLock { held in held.outcome != nil } }

    // --- [RESOLUTION]

    @discardableResult public func resolve(with outcome: Result<Success, Failure>) -> Bool {
        let waiters = state.withLock { held -> [UInt64: @Sendable (Result<Success, Failure>?) -> Void]? in
            switch held.outcome {
            case .some: return nil
            case nil:
                held.outcome = outcome
                return exchange(&held.waiters, with: [:])
            }
        }
        waiters?.values.forEach { waiter in waiter(outcome) }
        return waiters != nil
    }

    @discardableResult public func resolve(_ value: Success) -> Bool { resolve(with: .success(value)) }

    @discardableResult public func resolve() -> Bool where Success == Void { resolve(with: .success(())) }

    // --- [WAITING]

    public func outcome() async -> Result<Success, Failure>? {
        let id = reserve()
        let withdraw: @Sendable () -> Void = { self.state.withLock { held in held.waiters.removeValue(forKey: id) }?(nil) }
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                _ = register(id) { outcome in continuation.resume(returning: outcome) }.map { outcome in continuation.resume(returning: outcome) }
                (Task.isCancelled ? withdraw : nil)?()
            }
        } onCancel: {
            withdraw()
        }
        return Task.isCancelled ? nil : outcome
    }

    public func value(cancelled: Failure) async throws(Failure) -> Success { try await (outcome() ?? .failure(cancelled)).get() }

    public func value<Cancelled: Error>(cancelled: Cancelled) async throws(Cancelled) -> Success where Failure == Never {
        switch await outcome() {
        case .success(let value)?: value
        case nil: throw cancelled
        }
    }

    @available(*, noasync, message: "Await outcome() from asynchronous code") public func wait() -> Result<Success, Failure> {
        let resolved = DispatchSemaphore(value: 0)
        switch register(reserve(), { _ in resolved.signal() }) {
        case let outcome?: return outcome
        case nil:
            resolved.wait()
            return wait()
        }
    }

    private func reserve() -> UInt64 {
        state.withLock { held in
            defer { held.nextID += 1 }
            return held.nextID
        }
    }

    private func register(_ id: UInt64, _ waiter: @escaping @Sendable (Result<Success, Failure>?) -> Void) -> Result<Success, Failure>? {
        state.withLock { held in
            held.waiters[id] = held.outcome == nil ? waiter : nil
            return held.outcome
        }
    }
}
