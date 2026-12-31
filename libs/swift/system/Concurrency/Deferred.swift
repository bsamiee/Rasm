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

    // --- [RESOLUTION]

    @discardableResult public func resolve(with outcome: Result<Success, Failure>) -> Bool {
        let waiters = state.withLock { held -> [UInt: @Sendable () -> Void]? in
            let waiters = held.outcome == nil ? exchange(&held.waiters.entries, with: [:]) : nil
            held.outcome = held.outcome ?? outcome
            return waiters
        }
        waiters?.values.forEach { wake in wake() }
        return waiters != nil
    }

    @discardableResult public func resolve(_ value: Success) -> Bool { resolve(with: .success(value)) }

    @discardableResult public func resolve() -> Bool where Success == Void { resolve(with: .success(())) }

    // --- [WAITING]

    public func outcome() async -> Result<Success, Failure>? {
        let id = reserve()
        await withTaskCancellationHandler {
            await suspend(id)
        } onCancel: {
            state.withLock { held in held.waiters.entries.removeValue(forKey: id) }?()
        }
        return Task.isCancelled ? nil : result
    }

    public func value() async throws(Failure) -> Success where Failure: CancellableError { try await (outcome() ?? .failure(.cancelled)).get() }

    public func value() async throws(CancellationError) -> Success where Failure == Never {
        switch await outcome() {
        case .success(let value)?: value
        case nil: throw .cancelled
        }
    }

    public func wait() async -> Result<Success, Failure> {
        await suspend(reserve())
        return settled
    }

    @available(*, noasync, message: "Await wait() from asynchronous code") public func wait() -> Result<Success, Failure> {
        result
            ?? {
                let resolved = DispatchSemaphore(value: 0)
                install({ resolved.signal() }, for: reserve())
                resolved.wait()
                return settled
            }()
    }

    private var settled: Result<Success, Failure> {
        switch result {
        case let outcome?: outcome
        case nil: preconditionFailure("A waiter nobody cancels wakes to a stored outcome alone")
        }
    }

    private func suspend(_ id: UInt) async { await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in install({ continuation.resume() }, for: id) } }

    private func reserve() -> UInt { state.withLock { held in held.outcome == nil ? held.waiters.add({}) : 0 } }

    private func install(_ wake: @escaping @Sendable () -> Void, for id: UInt) {
        let displaced = state.withLock { held in held.waiters.entries.index(forKey: id).map { index in exchange(&held.waiters.entries.values[index], with: wake) } ?? wake }
        displaced()
    }
}
