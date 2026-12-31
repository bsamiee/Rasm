private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct ThrowingStream<Element: Sendable, Failure: Error>: AsyncSequence, Sendable {
    public struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        fileprivate enum Input {
            case stream(AsyncStream<Element>.Iterator, Ending)
            case pull(@Sendable () async -> Result<Element?, Failure>)
        }

        fileprivate var input: Input?

        public mutating func next() async throws(Failure) -> Element? { try await next(isolation: #isolation) }

        public mutating func next(isolation actor: isolated (any Actor)?) async throws(Failure) -> Element? {
            switch input.take() {
            case nil: return nil
            case .pull(let next):
                let value = try await next().get()
                input = value.map { _ in .pull(next) }
                return value
            case .stream(var elements, let ending):
                let value = await elements.next(isolation: actor)
                input = value.map { _ in .stream(elements, ending) }
                try (value == nil ? ending.outcome.result : nil)?.get()
                return value
            }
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
            let (stream, continuation) = ThrowingStream.makeStream(bufferingPolicy: bufferingPolicy, shared: outcome)
            elements.add(subscriber(continuation), initial: initial)
            return stream
        }

        public func stream<StartFailure: Error>(
            initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, source start: () throws(StartFailure) -> @Sendable () -> Void
        ) throws(StartFailure) -> ThrowingStream {
            let (stream, continuation) = ThrowingStream.makeStream(bufferingPolicy: bufferingPolicy, shared: outcome)
            try elements.add(subscriber(continuation), initial: initial, source: start)
            return stream
        }

        public func yield(_ element: Element) { elements.yield(element) }

        public func finish(throwing failure: Failure? = nil) {
            outcome.resolve(with: failure.map(Result.failure) ?? .success(()))
            elements.finish()
        }

        private func subscriber(_ stream: Continuation) -> Subscriber<Element> {
            Subscriber(
                send: { element in stream.yield(element) }, finish: { [outcome] in stream.finish(with: outcome.result ?? .success(())) },
                onTermination: { leave in stream.onTermination = { _ in leave() } })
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

        func terminate(_ reason: AsyncStream<Element>.Continuation.Termination, shared: Deferred<Void, Failure>?) {
            outcome.resolve(with: shared?.result ?? .success(()))
            let (producer, cleanup) = termination.withLock { held in
                held.reason = reason
                return (held.producer.take(), held.cleanup.take())
            }
            producer?.cancel()
            cleanup?(reason)
        }
    }

    private let open: @Sendable () -> AsyncIterator

    public init(unfolding produce: @escaping @Sendable () async throws(Failure) -> Element?, onCancel: (@Sendable () -> Void)? = nil) {
        let ending = Ending()
        self.init(
            elements: AsyncStream(
                unfolding: {
                    do throws(Failure) {
                        let value = try await produce()
                        (value == nil ? ending.outcome : nil)?.resolve()
                        return value
                    } catch {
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

    package init(pulling next: @escaping @Sendable () async -> Result<Element?, Failure>) { open = { AsyncIterator(input: .pull(next)) } }

    private init(elements: AsyncStream<Element>, ending: Ending) { open = { AsyncIterator(input: .stream(elements.makeAsyncIterator(), ending)) } }

    public static func makeStream(bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> (stream: Self, continuation: Continuation) {
        makeStream(bufferingPolicy: bufferingPolicy, shared: nil)
    }

    private static func makeStream(bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy, shared: Deferred<Void, Failure>?) -> (stream: Self, continuation: Continuation) {
        let (elements, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        let ending = Ending()
        continuation.onTermination = { reason in ending.terminate(reason, shared: shared) }
        return (Self(elements: elements, ending: ending), Continuation(elements: continuation, ending: ending))
    }

    public func makeAsyncIterator() -> AsyncIterator { open() }
}
