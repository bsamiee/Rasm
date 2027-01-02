private import AsyncAlgorithms
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct PerIterator<Iterator: AsyncIteratorProtocol>: AsyncSequence, Sendable {
    private let make: @Sendable () -> Iterator

    public init<Base: AsyncSequence & SendableMetatype>(_ source: @escaping @Sendable () -> Base) where Base.AsyncIterator == Iterator, Iterator: SendableMetatype {
        make = { source().makeAsyncIterator() }
    }

    package init(iterator: @escaping @Sendable () -> Iterator) { make = iterator }

    public func makeAsyncIterator() -> Iterator { make() }
}

public struct EndingIterator<Base: AsyncIteratorProtocol>: AsyncIteratorProtocol, ~Sendable {
    fileprivate var base: Base?

    public mutating func next(isolation actor: isolated (any Actor)?) async throws(Base.Failure) -> Base.Element? {
        var current = base.take()
        let element = try await current?.next(isolation: actor)
        base = element == nil ? nil : current
        return element
    }
}

public final class SingleReader<Base: AsyncSequence & Sendable>: AsyncSequence, Sendable {
    private let unclaimed: Mutex<Base?>

    fileprivate init(_ base: Base) { unclaimed = Mutex(base) }

    public func makeAsyncIterator() -> EndingIterator<Base.AsyncIterator> { EndingIterator(base: unclaimed.withLock { base in base.take() }?.makeAsyncIterator()) }
}

private struct Results<Base: AsyncIteratorProtocol>: AsyncIteratorProtocol, ~Sendable {
    var base: EndingIterator<Base>

    mutating func next(isolation actor: isolated (any Actor)?) async -> Result<Base.Element, Base.Failure>? {
        do throws(Base.Failure) { return try await base.next(isolation: actor).map(Result.success) } catch { return .failure(error) }
    }
}

private enum Coalesced<Base: AsyncSequence & Sendable, Key: Hashable & Sendable>: AsyncIteratorProtocol, ~Sendable where Base.Element: Sendable {
    case idle(Base, @Sendable (Base.Element) -> Key?, Int)
    case running(Backlog<Key, Base.Element>, ThrowingStream<Void, Base.Failure>.AsyncIterator)
    case finished

    mutating func next(isolation actor: isolated (any Actor)?) async throws(Base.Failure) -> Base.Element? {
        let backlog: Backlog<Key, Base.Element>
        var arrivals: ThrowingStream<Void, Base.Failure>.AsyncIterator
        switch (Task.isCancelled, exchange(&self, with: .finished)) {
        case (false, .idle(let source, let key, let limit)):
            let (stream, arrival) = ThrowingStream<Void, Base.Failure>.makeStream(bufferingPolicy: .bufferingNewest(1))
            backlog = Backlog(limit: limit, arrival: arrival.elements)
            arrival.onTermination = { [weak backlog] reason in (reason == .cancelled ? backlog : nil)?.cancel() }
            arrival.produce(isolation: nil) { _ async throws(Base.Failure) in
                var elements = source.makeAsyncIterator()
                while !Task.isCancelled, let element = try await elements.next(isolation: nil), !Task.isCancelled { _ = await backlog.append(element, for: key(element))?.outcome() }
            }
            arrivals = stream.makeAsyncIterator()
        case (false, .running(let pending, let iterator)): (backlog, arrivals) = (pending, iterator)
        default: return nil
        }
        let next = try await backlog.next(after: &arrivals, isolation: actor)
        self = next == nil ? .finished : .running(backlog, arrivals)
        return next?.element
    }
}

private struct Subscription: Sendable {
    private let stop = Deferred<Void, Never>()
    private let ended = Deferred<Void, Never>()

    var isActive: Bool { !ended.isResolved }

    func run(_ work: @escaping @Sendable () async -> Void) async {
        defer { ended.resolve() }
        await Task.race(work, against: { await stop.outcome() })
    }

    func cancel() { stop.resolve() }
    func join() async { _ = await ended.wait() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DiscardingTaskGroup {
    fileprivate mutating func subscribe(_ work: @escaping @Sendable () async -> Void) -> Subscription {
        let subscription = Subscription()
        addTask { await subscription.run(work) }
        return subscription
    }
}

extension AsyncSequence where Failure == Never {
    public func forEach<E: Error>(isolation _: isolated (any Actor)? = #isolation, _ operation: (Element) async throws(E) -> Void) async throws(E) {
        for await element in self { try await operation(element) }
    }
}

extension AsyncSequence {
    public func forEach(isolation _: isolated (any Actor)? = #isolation, _ operation: (Element) async throws(Failure) -> Void) async throws(Failure) {
        for try await element in self { try await operation(element) }
    }
}

extension AsyncSequence where Self: Sendable, Element: Sendable {
    public func forEachLatest(isolation: isolated (any Actor)? = #isolation, _ body: @escaping @Sendable (Element) async -> Void) async throws(Failure) {
        try await withDiscardingTaskGroup(returning: Result<Void, Failure>.self) { group in
            var active: Subscription?
            do throws(Failure) {
                try await forEach(isolation: isolation) { element async throws(Failure) in
                    active?.cancel()
                    await active?.join()
                    active = Task.isCancelled ? nil : group.subscribe { await body(element) }
                }
                return .success(())
            } catch {
                group.cancelAll()
                return .failure(error)
            }
        }.get()
    }

    public func forEachKeyed<Key: Hashable & Sendable, Value: Equatable & Sendable>(
        isolation: isolated (any Actor)? = #isolation, removed: (Key) -> Void = { _ in }, _ body: @escaping @Sendable (Key, Value) async -> Void
    ) async throws(Failure) where Element == [Key: Value] {
        try await withDiscardingTaskGroup(returning: Result<Void, Failure>.self) { group in
            var active: [Key: (value: Value, subscription: Subscription)] = [:]
            var outcome = Result<Void, Failure>.success(())
            do throws(Failure) {
                try await forEach(isolation: isolation) { current async throws(Failure) in
                    let retired = active.filter { key, entry in current[key] != entry.value || !entry.subscription.isActive }
                    retired.values.forEach { entry in entry.subscription.cancel() }
                    await withTaskCancellationShield { await retired.values.async.forEach { entry in await entry.subscription.join() } }
                    let cancelled = Task.isCancelled
                    active.keys.filter { key in !cancelled && current[key] == nil }.forEach(removed)
                    active =
                        cancelled
                        ? active
                        : current.mapKeyedValues { key, value in
                            let running = retired[key] == nil ? active[key] : nil
                            return running ?? (value: value, subscription: group.subscribe { await body(key, value) })
                        }
                }
            } catch { outcome = .failure(error) }
            group.cancelAll()
            await withTaskCancellationShield { await active.values.async.forEach { entry in await entry.subscription.join() } }
            active.keys.forEach(removed)
            return outcome
        }.get()
    }
}

extension AsyncSequence where Self: Sendable, Element == Void, Failure == Never {
    public func readings<Value: Equatable & Sendable>(_ read: @escaping @Sendable () async -> Value) -> some AsyncSequence<Value, Never> & Sendable {
        compactReadings({ .some(await read()) }, removingDuplicates: { previous, next in previous == next })
    }

    public func compactReadings<Value: Sendable>(
        _ read: @escaping @Sendable () async -> Value?, removingDuplicates isRepeated: @escaping @Sendable (Value, Value) -> Bool
    ) -> some AsyncSequence<Value, Never> & Sendable {
        chain(CollectionOfOne(()).async, self).map { _ in Task.isCancelled ? nil : await read() }.prefix { _ in !Task.isCancelled }.compacted().removeDuplicates(by: isRepeated)
    }
}

extension AsyncSequence where Self: Sendable {
    public func singleReader() -> SingleReader<Self> { SingleReader(self) }

    public func results() -> some AsyncSequence<Result<Element, Failure>, Never> & Sendable { PerIterator(iterator: { Results(base: EndingIterator(base: makeAsyncIterator())) }) }

    public func coalesced<Key: Hashable & Sendable>(by key: @escaping @Sendable (Element) -> Key?, limit: Int) -> some AsyncSequence<Element, Failure> & Sendable where Element: Sendable {
        PerIterator(iterator: { Coalesced.idle(self, key, limit) })
    }
}
