private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct ThrowingStream<Element: Sendable, Failure: Error>: AsyncSequence, Sendable {
    public struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        fileprivate var elements: AsyncStream<Element>.Iterator?
        fileprivate let ending: Ending

        public mutating func next() async throws(Failure) -> Element? { try await next(isolation: #isolation) }

        public mutating func next(isolation actor: isolated (any Actor)?) async throws(Failure) -> Element? {
            switch await elements?.next(isolation: actor) {
            case let element?: return element
            case nil:
                try elements.take().flatMap { _ in ending.outcome.result }?.get()
                return nil
            }
        }
    }

    fileprivate final class Ending: Sendable {
        struct Termination: Sendable {
            var reason: AsyncStream<Element>.Continuation.Termination?
            var producer: Task<Void, Never>?
            var cleanup: (@Sendable (AsyncStream<Element>.Continuation.Termination) -> Void)?
        }

        let outcome = Deferred<Void, Failure>()
        let termination = Mutex(Termination())

        func terminate(_ reason: AsyncStream<Element>.Continuation.Termination) {
            outcome.resolve(with: .success(()))
            let (producer, cleanup) = termination.withLock { held in
                held.reason = reason
                return (held.producer.take(), held.cleanup.take())
            }
            producer?.cancel()
            cleanup?(reason)
        }
    }

    public struct Continuation: Sendable {
        fileprivate let elements: AsyncStream<Element>.Continuation
        fileprivate let ending: Ending

        public var onTermination: (@Sendable (AsyncStream<Element>.Continuation.Termination) -> Void)? {
            get { ending.termination.withLock(\.cleanup) }
            nonmutating set {
                let (reason, previous) = ending.termination.withLock { held in (held.reason, exchange(&held.cleanup, with: held.reason == nil ? newValue : nil)) }
                extendLifetime(previous)
                let late: (@Sendable () -> Void)? = reason.map { reason in { @Sendable in newValue?(reason) } }
                late?()
            }
        }

        @discardableResult public func yield(_ element: Element) -> AsyncStream<Element>.Continuation.YieldResult { elements.yield(element) }

        public func finish(throwing failure: Failure? = nil) { finish(with: failure.map(Result.failure) ?? .success(())) }

        fileprivate func finish(with outcome: Result<Void, Failure>) {
            ending.outcome.resolve(with: outcome)
            elements.finish()
        }
    }

    public final class Broadcast: Sendable {
        private let elements = Concurrency::Broadcast<Element>()
        private let outcome = Deferred<Void, Failure>()

        public init() {}

        public func stream(initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> ThrowingStream {
            let (stream, continuation) = ThrowingStream.makeStream(bufferingPolicy: bufferingPolicy)
            elements.add(subscriber(continuation), initial: initial)
            return stream
        }

        public func stream<StartFailure: Error>(
            initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, source start: () throws(StartFailure) -> @Sendable () -> Void
        ) throws(StartFailure) -> ThrowingStream {
            let (stream, continuation) = ThrowingStream.makeStream(bufferingPolicy: bufferingPolicy)
            try elements.add(subscriber(continuation), initial: initial, source: start)
            return stream
        }

        private func subscriber(_ stream: Continuation) -> Subscriber<Element> {
            Subscriber(
                send: { element in stream.yield(element) }, finish: { [outcome] in stream.finish(with: outcome.result ?? .success(())) },
                onTermination: { leave in stream.onTermination = { _ in leave() } })
        }

        public func yield(_ element: Element) { elements.yield(element) }

        public func finish(throwing failure: Failure? = nil) {
            outcome.resolve(with: failure.map(Result.failure) ?? .success(()))
            elements.finish()
        }
    }

    private let open: @Sendable () -> AsyncIterator

    private init(elements: AsyncStream<Element>, ending: Ending) { open = { AsyncIterator(elements: elements.makeAsyncIterator(), ending: ending) } }

    package init(pulling next: @escaping @Sendable () async -> Result<Element?, Failure>) {
        open = { Self(unfolding: { () async throws(Failure) in try await next().get() }).makeAsyncIterator() }
    }

    public init(unfolding produce: @escaping @Sendable () async throws(Failure) -> Element?, onCancel: (@Sendable () -> Void)? = nil) {
        let ending = Ending()
        self.init(
            elements: AsyncStream(
                unfolding: {
                    do throws(Failure) { return try await produce() } catch {
                        ending.outcome.resolve(with: .failure(error))
                        return nil
                    }
                },
                onCancel: {
                    ending.outcome.resolve()
                    onCancel?()
                }), ending: ending)
    }

    public init(
        name: String? = nil, executorPreference: (any TaskExecutor)? = nil, bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded,
        _ produce: @escaping @Sendable (Continuation) async throws(Failure) -> Void
    ) {
        let (stream, continuation) = Self.makeStream(bufferingPolicy: bufferingPolicy)
        let producer = Task(name: name, executorPreference: executorPreference) {
            do throws(Failure) {
                try await produce(continuation)
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        continuation.ending.termination.withLock { held in held.reason == nil ? exchange(&held.producer, with: producer) : producer }?.cancel()
        self = stream
    }

    public static func makeStream(bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> (stream: Self, continuation: Continuation) {
        let (elements, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        let ending = Ending()
        continuation.onTermination = ending.terminate
        return (Self(elements: elements, ending: ending), Continuation(elements: continuation, ending: ending))
    }

    public func makeAsyncIterator() -> AsyncIterator { open() }
}
