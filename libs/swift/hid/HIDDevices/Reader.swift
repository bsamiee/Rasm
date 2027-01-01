internal import Concurrency
internal import DequeModule
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class Reader<Element: Sendable, Failure: Error>: AsyncSequence, Sendable {
    enum Read: Sendable {
        case ready(Result<Element?, Failure>)
        case waiting(Deferred<Void, Never>)

        init(_ elements: inout Deque<Element>, ended: Bool, failure: inout Failure?, signal: inout Deferred<Void, Never>?) {
            switch (elements.popFirst(), ended) {
            case (let element?, _): self = .ready(.success(element))
            case (nil, true): self = .ready(failure.take().map(Result.failure) ?? .success(nil))
            case (nil, false):
                let wake = Deferred<Void, Never>()
                signal = wake
                self = .waiting(wake)
            }
        }
    }

    fileprivate final class Owner: Sendable {
        let pending = Mutex(false)
        let read: @Sendable () -> Read
        let end: @Sendable (_ cancelled: Bool) -> Void

        init(read: @escaping @Sendable () -> Read, end: @escaping @Sendable (Bool) -> Void) { (self.read, self.end) = (read, end) }

        deinit { end(false) }

        func next() async -> Result<Element?, Failure> {
            switch read() {
            case .ready(let result): return result
            case .waiting(let signal):
                switch await signal.outcome() {
                case nil: end(true)
                case .some: ()
                }
                return await next()
            }
        }
    }

    struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        fileprivate var claim: Result<Owner, Failure>?
        fileprivate let busy: Failure

        mutating func next(isolation _: isolated (any Actor)?) async throws(Failure) -> Element? {
            switch try claim.take()?.get() {
            case nil: return nil
            case let current?:
                try current.pending.withLock { pending -> Result<Void, Failure> in exchange(&pending, with: true) ? .failure(busy) : .success(()) }.get()
                defer { current.pending.withLock { $0 = false } }
                let element = try await current.next().get()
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
