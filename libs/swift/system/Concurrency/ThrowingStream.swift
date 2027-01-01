private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct ThrowingStream<Element: Sendable, Failure: Error>: AsyncSequence, Sendable {
    fileprivate enum Input<Values> {
        case stream(Values, Ending)
        case pull(@Sendable () async -> Result<Element?, Failure>)
    }

    public struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        fileprivate var input: Input<(elements: AsyncStream<Element>.Iterator, producer: Task<Void, Never>?)>?

        public mutating func next(isolation actor: isolated (any Actor)?) async throws(Failure) -> Element? {
            switch input.take() {
            case nil: return nil
            case .pull(let next):
                let value = try await next().get()
                input = value == nil ? nil : .pull(next)
                return value
            case .stream(var stream, let ending):
                let value = await Task.withPriorityForwarded(to: stream.producer) { await stream.elements.next(isolation: actor) }
                switch value {
                case .some: input = .stream(stream, ending)
                case nil: try ending.outcome?.get()
                }
                return value
            }
        }
    }

    public struct Continuation: Hashable, Sendable {
        let elements: AsyncStream<Element>.Continuation
        fileprivate let ending: Ending

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.elements == rhs.elements }

        public func hash(into hasher: inout Hasher) { hasher.combine(elements) }

        public var onTermination: (@Sendable (AsyncStream<Element>.Continuation.Termination) -> Void)? {
            get { ending.state.withLock(\.cleanup) }
            nonmutating set {
                let (reason, previous) = ending.state.withLock { held in (held.reason, exchange(&held.cleanup, with: held.reason == nil ? newValue : nil)) }
                switch reason {
                case let reason?: newValue?(reason)
                case nil: extendLifetime(previous)
                }
            }
        }

        @discardableResult public func yield(_ element: Element) -> AsyncStream<Element>.Continuation.YieldResult { elements.yield(element) }

        @discardableResult public func yield() -> AsyncStream<Element>.Continuation.YieldResult where Element == Void { elements.yield() }

        @discardableResult public func yield(with result: Result<Element, Failure>) -> AsyncStream<Element>.Continuation.YieldResult {
            switch result {
            case .success(let element): return elements.yield(element)
            case .failure(let failure):
                finish(throwing: failure)
                return .terminated
            }
        }

        public func finish(throwing failure: Failure? = nil) { finish(with: failure.map(Result.failure) ?? .success(())) }

        public func finish(with outcome: Result<Void, Failure>) {
            ending.resolve(outcome)
            elements.finish()
        }

        func produce(
            name: String? = nil, priority: TaskPriority? = nil, executorPreference: (any TaskExecutor)? = nil, isolation: isolated (any Actor)? = #isolation,
            _ work: @escaping (Continuation) async throws(Failure) -> Void
        ) {
            let task = Task(name: name, priority: priority) {
                await withTaskExecutorPreference(executorPreference, isolation: isolation) { finish(with: await Result { () async throws(Failure) in try await work(self) }) }
            }
            ending.state.withLock { held in held.reason == nil ? exchange(&held.producer, with: task) : task }?.cancel()
        }
    }

    public final class Broadcast: Sendable {
        private let elements = Concurrency::Broadcast<Element>()
        private let shared = Ending()

        public init() {}

        public var hasSubscribers: Bool { elements.hasSubscribers }

        public func stream(initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> ThrowingStream {
            let (stream, subscriber) = subscription(bufferingPolicy)
            elements.add(subscriber, initial: initial)
            return stream
        }

        public func stream<StartFailure: Error>(
            initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, source start: () throws(StartFailure) -> @Sendable () -> Void
        ) throws(StartFailure) -> ThrowingStream {
            let (stream, subscriber) = subscription(bufferingPolicy)
            try elements.add(subscriber, initial: initial, source: start)
            return stream
        }

        public func yield(_ element: Element) { elements.yield(element) }

        public func enqueue(element: Element) -> (@Sendable () -> Void)? { elements.enqueue(element: element) }

        public func enqueue(_ batch: [Element]) -> (@Sendable () -> Void)? { elements.enqueue(batch) }

        public func finish(throwing failure: Failure? = nil) {
            shared.resolve(failure.map(Result.failure) ?? .success(()))
            elements.finish()
        }

        private func subscription(_ policy: AsyncStream<Element>.Continuation.BufferingPolicy) -> (ThrowingStream, Subscriber<Element>) {
            let (stream, continuation) = ThrowingStream.makeStream(policy, sharing: shared)
            let subscriber = Subscriber<Element>(
                send: { element in continuation.yield(element) }, finish: { [shared] in continuation.finish(with: shared.outcome ?? .success(())) },
                onTermination: { leave in continuation.onTermination = { _ in leave() } })
            return (stream, subscriber)
        }
    }

    fileprivate final class Ending: Sendable {
        struct State: Sendable {
            var outcome: Result<Void, Failure>?
            var reason: AsyncStream<Element>.Continuation.Termination?
            var producer: Task<Void, Never>?
            var cleanup: (@Sendable (AsyncStream<Element>.Continuation.Termination) -> Void)?
        }

        let state = Mutex(State())

        var outcome: Result<Void, Failure>? { state.withLock(\.outcome) }

        @discardableResult func resolve(_ outcome: Result<Void, Failure> = .success(())) -> Bool {
            state.withLock { held in
                let first = held.outcome == nil
                held.outcome = held.outcome ?? outcome
                return first
            }
        }

        func terminate(_ reason: AsyncStream<Element>.Continuation.Termination, sharing shared: Ending?) {
            let terminal = shared?.outcome ?? .success(())
            let (producer, cleanup) = state.withLock { held in
                held.outcome = held.outcome ?? terminal
                held.reason = reason
                return (held.producer.take(), held.cleanup.take())
            }
            producer?.cancel()
            cleanup?(reason)
        }
    }

    private let input: Input<AsyncStream<Element>>

    public func makeAsyncIterator() -> AsyncIterator {
        switch input {
        case .stream(let elements, let ending): AsyncIterator(input: .stream((elements.makeAsyncIterator(), ending.state.withLock(\.producer)), ending))
        case .pull(let next): AsyncIterator(input: .pull(next))
        }
    }
}

extension ThrowingStream.Input: Sendable where Values: Sendable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ThrowingStream {
    public init(pulling next: @escaping @Sendable () async -> Result<Element?, Failure>) { input = .pull(next) }

    public init(unfolding produce: @escaping @Sendable () async throws(Failure) -> Element?, onCancel: (@Sendable () -> Void)? = nil) {
        let ending = Ending()
        let elements = AsyncStream<Element>(
            unfolding: {
                switch await Result(catching: produce) {
                case .success(let value?): return Task.isCancelled ? nil : value
                case .success(nil): ending.resolve()
                case .failure(let failure): ending.resolve(.failure(failure))
                }
                return nil
            }, onCancel: { (ending.resolve() ? onCancel : nil)?() })
        input = .stream(elements, ending)
    }

    public init(
        name: String? = nil, priority: TaskPriority? = nil, executorPreference: (any TaskExecutor)? = nil, bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded,
        isolation: isolated (any Actor)? = #isolation, _ produce: @escaping (Continuation) async throws(Failure) -> Void
    ) {
        let (stream, continuation) = Self.makeStream(bufferingPolicy: bufferingPolicy)
        continuation.produce(name: name, priority: priority, executorPreference: executorPreference, isolation: isolation, produce)
        self = stream
    }

    public static func makeStream(bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> (stream: Self, continuation: Continuation) {
        makeStream(bufferingPolicy, sharing: nil)
    }

    private static func makeStream(_ policy: AsyncStream<Element>.Continuation.BufferingPolicy, sharing shared: Ending?) -> (Self, Continuation) {
        let (elements, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: policy)
        let ending = Ending()
        continuation.onTermination = { ending.terminate($0, sharing: shared) }
        return (Self(input: .stream(elements, ending)), Continuation(elements: continuation, ending: ending))
    }
}
