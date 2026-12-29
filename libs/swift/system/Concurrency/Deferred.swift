private import Dispatch
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Deferred<Success: Sendable, Failure: Error>: Sendable {
    struct State {
        var outcome: Result<Success, Failure>?
        var nextID: UInt64 = 0
        var waiters: [UInt64: @Sendable (Result<Success, Failure>) -> Void] = [:]
    }

    let state = Mutex(State())

    public init() {}

    public var isResolved: Bool { state.withLock { held in held.outcome != nil } }

    // --- [RESOLUTION]

    @discardableResult public func resolve(with outcome: Result<Success, Failure>) -> Bool {
        let waiters = state.withLock { held -> [UInt64: @Sendable (Result<Success, Failure>) -> Void]? in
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
        switch (Task.isCancelled, state.withLock(\.outcome)) {
        case (true, _): return nil
        case (false, let outcome?): return outcome
        case (false, nil):
            let (answers, answer) = AsyncStream<Result<Success, Failure>>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let id = notify { outcome in answer.yield(outcome) }
            defer { state.withLock { held in held.waiters[id] = nil } }
            let outcome = await answers.first { _ in true }
            return Task.isCancelled ? nil : outcome
        }
    }

    public func value() async throws(Failure) -> Success where Failure: CancellableError { try await (outcome() ?? .failure(.cancelled)).get() }

    public func value() async throws(CancellationError) -> Success where Failure == Never {
        switch await outcome() {
        case .success(let value)?: value
        case nil: throw .cancelled
        }
    }

    public func wait() async -> Result<Success, Failure> { await withCheckedContinuation { continuation in _ = notify { continuation.resume(returning: $0) } } }

    @available(*, noasync, message: "Await wait() from asynchronous code") public func wait() -> Result<Success, Failure> {
        let resolved = DispatchSemaphore(value: 0)
        notify { _ in resolved.signal() }
        resolved.wait()
        return switch state.withLock(\.outcome) {
        case let outcome?: outcome
        case nil: preconditionFailure("A waiter hears of a stored outcome alone")
        }
    }

    @discardableResult private func notify(_ waiter: @escaping @Sendable (Result<Success, Failure>) -> Void) -> UInt64 {
        let (id, outcome) = state.withLock { held -> (UInt64, Result<Success, Failure>?) in
            defer { held.nextID += 1 }
            switch held.outcome {
            case let outcome?: return (held.nextID, outcome)
            case nil:
                held.waiters[held.nextID] = waiter
                return (held.nextID, nil)
            }
        }
        switch outcome {
        case let outcome?: waiter(outcome)
        case nil: ()
        }
        return id
    }
}
