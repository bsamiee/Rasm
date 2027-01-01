internal import Concurrency
internal import DequeModule
private import Encoding
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class Reader<Element: Sendable, Failure: Error>: AsyncSequence, Sendable {
    struct Read: Sendable {
        let result: Result<Element?, Failure>
        let wake: Deferred<Void, Never>?

        init(_ elements: inout Deque<Element>, ended: Bool, failure: inout Failure?, signal: inout Deferred<Void, Never>?) {
            let element = elements.popFirst()
            result = element == nil && ended ? failure.take().map(Result.failure) ?? .success(nil) : .success(element)
            wake = element == nil && !ended ? Deferred() : nil
            signal = wake
        }
    }

    fileprivate final class Owner: Sendable {
        private let read: @Sendable () -> Read
        private let state: Mutex<(pending: Bool, end: (@Sendable (Bool) -> Void)?)>

        init(read: @escaping @Sendable () -> Read, end: @escaping @Sendable (Bool) -> Void) {
            self.read = read
            state = Mutex((false, end))
        }

        deinit { finish(false) }

        private func finish(_ cancelled: Bool) { state.withLock { $0.end.take() }?(cancelled) }

        func next(or busy: Failure) async throws(Failure) -> Element? {
            try Failure.require(state.withLock { !exchange(&$0.pending, with: true) }, busy)
            defer { state.withLock { $0.pending = false } }
            return try await withTaskCancellationHandler {
                let step = read()
                switch step.wake {
                case nil: return step.result
                case let wake?:
                    await wake.wait().get()
                    return read().result
                }
            } onCancel: {
                self.finish(true)
            }.get()
        }
    }

    struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        fileprivate var claim: Result<Owner, Failure>?
        fileprivate let busy: Failure

        mutating func next(isolation _: isolated (any Actor)?) async throws(Failure) -> Element? {
            switch try claim.take()?.get() {
            case nil: return nil
            case let current?:
                let element = try await current.next(or: busy)
                claim = element == nil ? nil : .success(current)
                return element
            }
        }
    }

    private let unclaimed: Mutex<Owner?>
    private let busy: Failure

    init(busy: Failure, read: @escaping @Sendable () -> Read, end: @escaping @Sendable (Bool) -> Void) {
        unclaimed = Mutex(Owner(read: read, end: end))
        self.busy = busy
    }

    func makeAsyncIterator() -> AsyncIterator {
        let owner = unclaimed.withLock { $0.take() }
        return AsyncIterator(claim: owner.map(Result.success) ?? .failure(busy), busy: busy)
    }
}
