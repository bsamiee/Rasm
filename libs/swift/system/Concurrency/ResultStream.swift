private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct ResultStream<Element: Sendable, Failure: Error>: AsyncSequence, Sendable {
    public struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        fileprivate var arrivals: AsyncStream<Element>.Iterator?
        fileprivate let ending: Ending

        public mutating func next() async throws(Failure) -> Element? { try await next(isolation: #isolation) }

        public mutating func next(isolation actor: isolated (any Actor)?) async throws(Failure) -> Element? {
            switch await arrivals?.next(isolation: actor) {
            case let element?: return element
            case nil:
                let outcome = arrivals.take().flatMap { _ in ending.outcome }
                try outcome?.get()
                return nil
            }
        }
    }

    fileprivate final class Ending: Sendable {
        private let state = Mutex<Result<Void, Failure>?>(nil)

        var outcome: Result<Void, Failure>? { state.withLock { held in held } }

        func resolve(_ failure: Failure?) { state.withLock { held in held = held ?? failure.map(Result.failure) ?? .success(()) } }
    }

    public struct Continuation: Sendable {
        fileprivate let arrivals: AsyncStream<Element>.Continuation
        fileprivate let ending: Ending

        public var onTermination: (@Sendable (AsyncStream<Element>.Continuation.Termination) -> Void)? {
            get { arrivals.onTermination }
            nonmutating set { arrivals.onTermination = newValue }
        }

        @discardableResult public func yield(_ element: Element) -> AsyncStream<Element>.Continuation.YieldResult { arrivals.yield(element) }

        public func finish(throwing failure: Failure? = nil) {
            ending.resolve(failure)
            arrivals.finish()
        }
    }

    public final class Broadcast: Sendable {
        private let arrivals = Concurrency::Broadcast<Element>()
        private let ending = Ending()

        public init() {}

        public func stream(
            initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, source start: () throws(Failure) -> (@Sendable () -> Void)? = { nil }
        ) throws(Failure) -> ResultStream { ResultStream(try arrivals.stream(initial: initial, bufferingPolicy: bufferingPolicy, source: start), ending: ending) }

        public func yield(_ value: Element) { arrivals.yield(value) }

        public func finish(throwing failure: Failure? = nil) {
            ending.resolve(failure)
            arrivals.finish()
        }
    }

    private let arrivals: AsyncStream<Element>
    private let ending: Ending

    private init(_ arrivals: AsyncStream<Element>, ending: Ending) { (self.arrivals, self.ending) = (arrivals, ending) }

    public init(unfolding produce: @escaping @Sendable () async throws(Failure) -> Element?, onCancel: (@Sendable () -> Void)? = nil) {
        let ending = Ending()
        self.init(
            AsyncStream(
                unfolding: {
                    do throws(Failure) { return try await produce() } catch {
                        ending.resolve(error)
                        return nil
                    }
                }, onCancel: onCancel), ending: ending)
    }

    public static func makeStream(bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> (stream: Self, continuation: Continuation) {
        let (arrivals, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        let ending = Ending()
        return (Self(arrivals, ending: ending), Continuation(arrivals: continuation, ending: ending))
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(arrivals: arrivals.makeAsyncIterator(), ending: ending) }
}

private struct Results<Base: AsyncSequence & Sendable>: AsyncSequence, Sendable {
    struct AsyncIterator: AsyncIteratorProtocol {
        var base: Base.AsyncIterator

        mutating func next(isolation actor: isolated (any Actor)?) async -> Result<Base.Element, Base.Failure>? {
            do throws(Base.Failure) { return try await base.next(isolation: actor).map(Result.success) } catch { return .failure(error) }
        }
    }

    let base: Base

    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(base: base.makeAsyncIterator()) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AsyncSequence where Self: Sendable, Element: Sendable { public func results() -> some AsyncSequence<Result<Element, Failure>, Never> & Sendable { Results(base: self) } }
