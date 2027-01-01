private import Dispatch
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Deferred<Success: Sendable, Failure: Error>: Sendable {
    private struct State: Sendable {
        var outcome: Result<Success, Failure>?
        var waiters = Registrations<@Sendable () -> Void>()
    }

    private let state = Mutex(State())

    public init() {}

    public var result: Result<Success, Failure>? { state.withLock(\.outcome) }
    public var isResolved: Bool { result != nil }

    private var settled: Result<Success, Failure> {
        switch result {
        case let outcome?: outcome
        case nil: preconditionFailure("A waiter nobody cancels wakes to a stored outcome alone")
        }
    }

    // --- [RESOLUTION]

    @discardableResult public func resolve(with outcome: Result<Success, Failure>) -> Bool {
        let waiters = state.withLock { held -> [UInt: @Sendable () -> Void]? in
            switch held.outcome {
            case .some: return nil
            case nil:
                held.outcome = outcome
                return exchange(&held.waiters.entries, with: [:])
            }
        }
        waiters?.values.forEach { wake in wake() }
        return waiters != nil
    }

    @discardableResult public func resolve(_ value: Success) -> Bool { resolve(with: .success(value)) }
    @discardableResult public func resolve() -> Bool where Success == Void { resolve(with: .success(())) }

    // --- [WAITING]

    public func outcome() async -> Result<Success, Failure>? {
        let (ready, id) = state.withLock { held in (held.outcome, held.outcome == nil && !Task.isCancelled ? held.waiters.add({}) : nil) }
        switch id {
        case nil: return Task.isCancelled ? nil : ready
        case let id?:
            await withTaskCancellationHandler {
                await suspend(id)
            } onCancel: {
                state.withLock { held in held.waiters.entries.removeValue(forKey: id) }?()
            }
            return Task.isCancelled ? nil : result
        }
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
        case let answer?: return answer
        case nil:
            await suspend(nil)
            return settled
        }
    }

    @available(*, noasync, message: "Await wait() from asynchronous code") public func wait() -> Result<Success, Failure> {
        let signal = state.withLock { held -> DispatchSemaphore? in
            switch held.outcome {
            case .some: return nil
            case nil:
                let signal = DispatchSemaphore(value: 0)
                _ = held.waiters.add { signal.signal() }
                return signal
            }
        }
        signal?.wait()
        return settled
    }

    private func suspend(_ id: UInt?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let wake: @Sendable () -> Void = { continuation.resume() }
            let ready = state.withLock { held in
                switch (id, held.outcome) {
                case (_, .some): return true
                case (let id?, nil): return held.waiters.entries.index(forKey: id).map { index in held.waiters.entries.values[index] = wake } == nil
                case (nil, nil):
                    _ = held.waiters.add(wake)
                    return false
                }
            }
            (ready ? wake : nil)?()
        }
    }
}
