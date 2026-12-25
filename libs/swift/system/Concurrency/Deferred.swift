private import Dispatch
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Deferred<Success: Sendable, Failure: Error>: Sendable {
    private struct State {
        var outcome: Result<Success, Failure>?
        var nextID: UInt64 = 0
        var waiters: [UInt64: @Sendable (Result<Success, Failure>) -> Void] = [:]

        mutating func add(_ waiter: @escaping @Sendable (Result<Success, Failure>) -> Void) -> (id: UInt64, answers: [Result<Success, Failure>]) {
            defer { nextID += 1 }
            switch outcome {
            case nil:
                waiters[nextID] = waiter
                return (nextID, [])
            case let outcome?: return (nextID, [outcome])
            }
        }
    }

    private let state = Mutex(State())

    public init() {}

    public var isResolved: Bool { state.withLock { held in held.outcome != nil } }

    var waiterCount: Int { state.withLock { held in held.waiters.count } }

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
        switch (Task.isCancelled, state.withLock { held in held.outcome }) {
        case (true, _): nil
        case (false, let outcome?): outcome
        case (false, nil): await firstAnswer()
        }
    }

    public func value() async throws(Failure) -> Success where Failure: CancellableError { try await (outcome() ?? .failure(.cancelled)).get() }

    public func value() async throws(CancellationError) -> Success where Failure == Never {
        switch await outcome() {
        case .success(let value)?: value
        case nil: throw .cancelled
        }
    }

    @available(*, noasync, message: "Await outcome() from asynchronous code") public func wait() -> Result<Success, Failure> {
        let resolved = DispatchSemaphore(value: 0)
        notify { _ in resolved.signal() }
        resolved.wait()
        return switch state.withLock({ held in held.outcome }) {
        case let outcome?: outcome
        case nil: preconditionFailure("A waiter hears of a stored outcome alone")
        }
    }

    private func firstAnswer() async -> Result<Success, Failure>? {
        let (answers, answer) = AsyncStream<Result<Success, Failure>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let id = notify { outcome in answer.yield(outcome) }
        defer { state.withLock { held in held.waiters[id] = nil } }
        var received = answers.makeAsyncIterator()
        let outcome = await received.next(isolation: #isolation)
        return Task.isCancelled ? nil : outcome
    }

    @discardableResult private func notify(_ waiter: @escaping @Sendable (Result<Success, Failure>) -> Void) -> UInt64 {
        let (id, answers) = state.withLock { held in held.add(waiter) }
        answers.forEach(waiter)
        return id
    }
}
