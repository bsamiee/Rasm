private import AsyncAlgorithms
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package struct EndingIterator<Base: AsyncIteratorProtocol>: AsyncIteratorProtocol, ~Sendable {
    fileprivate var base: Base?

    package mutating func next(isolation actor: isolated (any Actor)?) async throws(Base.Failure) -> Base.Element? {
        var current = base.take()
        let element = try await current?.next(isolation: actor)
        base = element == nil ? nil : current
        return element
    }
}

package final class SingleReader<Base: AsyncSequence & Sendable>: AsyncSequence, Sendable {
    private let unclaimed: Mutex<Base?>

    fileprivate init(_ base: Base) { unclaimed = Mutex(base) }

    package func makeAsyncIterator() -> EndingIterator<Base.AsyncIterator> { EndingIterator(base: unclaimed.withLock { base in base.take() }?.makeAsyncIterator()) }
}

private struct Results<Base: AsyncSequence & Sendable>: AsyncSequence, Sendable {
    struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        var base: EndingIterator<Base.AsyncIterator>

        mutating func next(isolation actor: isolated (any Actor)?) async -> Result<Base.Element, Base.Failure>? {
            do throws(Base.Failure) { return try await base.next(isolation: actor).map(Result.success) } catch { return .failure(error) }
        }
    }

    let base: Base

    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(base: EndingIterator(base: base.makeAsyncIterator())) }
}

private struct Coalesced<Base: AsyncSequence & Sendable, Key: Hashable & Sendable>: AsyncSequence, Sendable where Base.Element: Sendable {
    struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
        let sequence: Coalesced
        let backlog: Backlog<Key, Base.Element>
        var arrivals: EndingIterator<ThrowingStream<Void, Base.Failure>.AsyncIterator>?

        mutating func next(isolation actor: isolated (any Actor)?) async throws(Base.Failure) -> Base.Element? {
            var current = arrivals ?? EndingIterator(base: Task.isCancelled ? nil : sequence.arrivals(filling: backlog))
            defer {
                (Task.isCancelled ? backlog : nil)?.cancel()
                arrivals = current
            }
            return try await backlog.next(after: &current, isolation: actor)?.element
        }
    }

    let source: Base
    let key: @Sendable (Base.Element) -> Key?
    let limit: Int

    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(sequence: self, backlog: Backlog(limit: limit)) }

    private func arrivals(filling backlog: Backlog<Key, Base.Element>) -> ThrowingStream<Void, Base.Failure>.AsyncIterator {
        let arrivals = ThrowingStream<Void, Base.Failure>(bufferingPolicy: .bufferingNewest(1)) { [source, key] arrival async throws(Base.Failure) in
            var elements = source.makeAsyncIterator()
            while !Task.isCancelled, let element = try await elements.next(isolation: nil), !Task.isCancelled {
                let space = backlog.append(element, for: key(element))
                arrival.yield(())
                _ = await space?.outcome()
            }
        }
        return arrivals.makeAsyncIterator()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

extension AsyncSequence where Self: Sendable, Element == Void, Failure == Never {
    public func readings<Value: Equatable & Sendable>(_ read: @escaping @Sendable () async -> Value) -> some AsyncSequence<Value, Never> & Sendable {
        compactReadings({ .some(await read()) }, removingDuplicates: { previous, next in previous == next })
    }

    public func compactReadings<Value: Sendable>(
        _ read: @escaping @Sendable () async -> Value?, removingDuplicates isRepeated: @escaping @Sendable (Value, Value) -> Bool
    ) -> some AsyncSequence<Value, Never> & Sendable {
        chain([()].async, self).compactMap { _ in
            let value = Task.isCancelled ? nil : await read()
            return Task.isCancelled ? nil : value
        }.removeDuplicates(by: isRepeated)
    }
}

extension AsyncSequence where Self: Sendable, Element: Sendable {
    public func results() -> some AsyncSequence<Result<Element, Failure>, Never> & Sendable { Results(base: self) }

    public func coalesced<Key: Hashable & Sendable>(by key: @escaping @Sendable (Element) -> Key?, limit: Int) -> some AsyncSequence<Element, Failure> & Sendable {
        Coalesced(source: self, key: key, limit: limit)
    }
}

extension AsyncSequence where Self: Sendable { package func singleReader() -> SingleReader<Self> { SingleReader(self) } }
