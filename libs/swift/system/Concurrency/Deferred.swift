private import Dispatch
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Deferred<Success: Sendable, Failure: Error>: Sendable {
    private struct Waiter: ~Copyable, Sendable {
        let id: UInt?
        let continuation: Continuation<Result<Success, Failure>?, Never>

        consuming func resume(returning answer: Result<Success, Failure>?) { continuation.resume(returning: answer) }
    }

    private struct State: ~Copyable, Sendable {
        var outcome: Result<Success, Failure>?
        var threads: DispatchGroup?
        var head: Waiter?
        var others = UniqueArray<Waiter>()
        var next: UInt = 0

        mutating func reserve() -> UInt {
            defer { next += 1 }
            return next
        }

        mutating func remove(_ id: UInt) -> Waiter? {
            switch head?.id {
            case id?: head.take()
            default:
                others.indices.first { others[$0].id == id }.map { index in
                    others.swapAt(index, others.count - 1)
                    return others.removeLast()
                }
            }
        }

        mutating func resume(with answer: Result<Success, Failure>) {
            threads?.leave()
            head.take()?.resume(returning: answer)
            while let waiter = others.popLast() { waiter.resume(returning: answer) }
        }
    }

    private let state = Mutex(State())

    public init() {}

    public var result: Result<Success, Failure>? { state.withLock { $0.outcome } }
    public var isResolved: Bool { state.withLock { $0.outcome != nil } }

    @discardableResult public func resolve(with outcome: Result<Success, Failure>) -> Bool {
        var pending = state.withLock { held -> State? in held.outcome == nil ? exchange(&held, with: State(outcome: outcome)) : nil }
        pending?.resume(with: outcome)
        return pending != nil
    }

    @discardableResult public func resolve(_ value: Success) -> Bool { resolve(with: .success(value)) }
    @discardableResult public func resolve() -> Bool where Success == Void { resolve(with: .success(())) }

    public func outcome() async -> Result<Success, Failure>? {
        let (ready, id) = state.withLock { held in (held.outcome, held.outcome == nil && !Task.isCancelled ? held.reserve() : nil) }
        let answer =
            switch id {
            case nil: ready
            case let id?:
                await withTaskCancellationHandler {
                    await suspend(id)
                } onCancel: {
                    state.withLock { $0.remove(id) }?.resume(returning: nil)
                }
            }
        return Task.isCancelled ? nil : answer
    }

    public func value() async throws(Failure) -> Success where Failure: CancellableError { try await (outcome() ?? .failure(.cancelled)).get() }

    public func value() async throws(CancellationError) -> Success where Failure == Never {
        switch await outcome() {
        case .success(let value)?: value
        case nil: throw .cancelled
        }
    }

    public func wait() async -> Result<Success, Failure> {
        switch result {
        case let answer?: answer
        case nil: Self.settled(await suspend(nil))
        }
    }

    @available(*, noasync, message: "Await wait() from asynchronous code") public func wait() -> Result<Success, Failure> {
        let (ready, signal) = state.withLock { held in
            switch (held.outcome, held.threads) {
            case (nil, nil):
                let threads = DispatchGroup()
                threads.enter()
                held.threads = threads
            default: break
            }
            return (held.outcome, held.threads)
        }
        signal?.wait()
        return Self.settled(ready ?? result)
    }

    private func suspend(_ id: UInt?) async -> Result<Success, Failure>? {
        await withContinuation(of: Result<Success, Failure>?.self) { continuation in
            var incoming = Optional.some(Waiter(id: id, continuation: continuation))
            let ready = state.withLock { held in
                let awaiting = held.outcome == nil && (id == nil || !Task.isCancelled)
                let previous = awaiting ? exchange(&held.head, with: incoming.take()) : nil
                switch consume previous {
                case let waiter?: held.others.append(waiter)
                case nil: break
                }
                return held.outcome
            }
            incoming.take()?.resume(returning: ready)
        }
    }

    private static func settled(_ answer: Result<Success, Failure>?) -> Result<Success, Failure> {
        switch answer {
        case let outcome?: outcome
        case nil: preconditionFailure("A waiter nobody cancels wakes to a stored outcome alone")
        }
    }
}
