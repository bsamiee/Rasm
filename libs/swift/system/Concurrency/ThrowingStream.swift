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
                try elements.take().flatMap { _ in ending.outcome }?.get()
                return nil
            }
        }
    }

    fileprivate final class Ending: Sendable {
        struct State {
            var outcome: Result<Void, Failure>?
            var producer: Task<Void, Never>?
            var reason: AsyncStream<Element>.Continuation.Termination?
            var cleanup: (@Sendable (AsyncStream<Element>.Continuation.Termination) -> Void)?
        }

        let state = Mutex(State())

        var outcome: Result<Void, Failure>? { state.withLock(\.outcome) }

        func resolve(_ failure: Failure?) { state.withLock { held in held.outcome = held.outcome ?? failure.map(Result.failure) ?? .success(()) } }

        func terminate(_ reason: AsyncStream<Element>.Continuation.Termination) {
            let (producer, cleanup) = state.withLock { held in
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
            get { ending.state.withLock(\.cleanup) }
            nonmutating set {
                let (reason, previous) = ending.state.withLock { held in (held.reason, exchange(&held.cleanup, with: held.reason == nil ? newValue : nil)) }
                extendLifetime(previous)
                _ = reason.map { newValue?($0) }
            }
        }

        @discardableResult public func yield(_ element: Element) -> AsyncStream<Element>.Continuation.YieldResult { elements.yield(element) }

        public func finish(throwing failure: Failure? = nil) {
            ending.resolve(failure)
            elements.finish()
        }
    }

    public final class Broadcast: Sendable {
        private let elements = Concurrency::Broadcast<Element>()
        private let ending = Ending()

        public init() {}

        public func stream(initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> ThrowingStream {
            ThrowingStream(elements: elements.stream(initial: initial, bufferingPolicy: bufferingPolicy), ending: ending)
        }

        public func stream(
            initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, source start: () throws(Failure) -> @Sendable () -> Void
        ) throws(Failure) -> ThrowingStream { ThrowingStream(elements: try elements.stream(initial: initial, bufferingPolicy: bufferingPolicy, source: start), ending: ending) }

        public func yield(_ element: Element) { elements.yield(element) }

        public func finish(throwing failure: Failure? = nil) {
            ending.resolve(failure)
            elements.finish()
        }
    }

    private let elements: AsyncStream<Element>
    private let ending: Ending

    private init(elements: AsyncStream<Element>, ending: Ending) { (self.elements, self.ending) = (elements, ending) }

    public init(unfolding produce: @escaping @Sendable () async throws(Failure) -> Element?, onCancel: (@Sendable () -> Void)? = nil) {
        let ending = Ending()
        self.init(
            elements: AsyncStream(
                unfolding: {
                    do throws(Failure) { return try await produce() } catch {
                        ending.resolve(error)
                        return nil
                    }
                }, onCancel: onCancel), ending: ending)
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
        continuation.ending.state.withLock { held in held.reason == nil ? exchange(&held.producer, with: producer) : producer }?.cancel()
        self = stream
    }

    public static func makeStream(bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> (stream: Self, continuation: Continuation) {
        let (elements, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        let ending = Ending()
        continuation.onTermination = ending.terminate
        return (Self(elements: elements, ending: ending), Continuation(elements: continuation, ending: ending))
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(elements: elements.makeAsyncIterator(), ending: ending) }
}
