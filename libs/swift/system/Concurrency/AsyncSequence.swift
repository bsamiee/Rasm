private import OrderedCollections
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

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

private final class Backlog<Key: Hashable & Sendable, Element: Sendable, Failure: Error>: Sendable {
    private enum Slot: Hashable, Sendable {
        case keyed(Key)
        case single(UInt64)
    }

    private let limit: Int
    private let waiting = Mutex<(elements: OrderedDictionary<Slot, Element>, singles: Int, nextID: UInt64, failure: Failure?)>(([:], 0, 0, nil))
    private let arrivals: AsyncStream<Void>
    private let arrival: AsyncStream<Void>.Continuation

    init(limit: Int) {
        self.limit = limit
        (arrivals, arrival) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func insert(_ element: Element, for key: Key?) {
        let replaced = waiting.withLock { waiting -> Element? in
            switch key {
            case let key?:
                let replaced = waiting.elements.removeValue(forKey: .keyed(key))
                waiting.elements[.keyed(key)] = element
                return replaced
            case nil where waiting.singles < limit:
                (waiting.singles, waiting.nextID) = (waiting.singles + 1, waiting.nextID + 1)
                waiting.elements[.single(waiting.nextID)] = element
                return nil
            case nil: return nil
            }
        }
        withExtendedLifetime(replaced) { _ = arrival.yield() }
    }

    func finish(throwing failure: Failure?) {
        waiting.withLock { waiting in waiting.failure = failure }
        arrival.finish()
    }

    func next() async throws(Failure) -> Element? {
        let outcome: Result<Element, Failure>? =
            switch take() {
            case let ready?: ready
            case nil: await arrivals.compactMap { _ in self.take() }.first { _ in true } ?? take()
            }
        return try outcome?.get()
    }

    private func take() -> Result<Element, Failure>? {
        waiting.withLock { waiting in
            let first = waiting.elements.isEmpty || Task.isCancelled ? nil : waiting.elements.removeFirst()
            switch first {
            case (.single, let value)?:
                waiting.singles -= 1
                return .success(value)
            case (.keyed, let value)?: return .success(value)
            case nil where Task.isCancelled: return nil
            case nil: return waiting.failure.take().map(Result.failure)
            }
        }
    }
}

private struct Coalesced<Base: AsyncSequence & Sendable, Key: Hashable & Sendable>: AsyncSequence, Sendable where Base.Element: Sendable {
    fileprivate final class Production: Sendable {
        let backlog: Backlog<Key, Base.Element, Base.Failure>
        let pump: Task<Void, Never>

        init(_ source: Base, key: @escaping @Sendable (Base.Element) -> Key?, limit: Int) {
            let backlog = Backlog<Key, Base.Element, Base.Failure>(limit: limit)
            self.backlog = backlog
            pump = Task {
                do throws(Base.Failure) {
                    try await source.results().prefix { _ in !Task.isCancelled }.forEach { result async throws(Base.Failure) in
                        let element = try result.get()
                        backlog.insert(element, for: key(element))
                    }
                    backlog.finish(throwing: nil)
                } catch { backlog.finish(throwing: error) }
            }
        }

        deinit { pump.cancel() }
    }

    struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate var production: Production?

        mutating func next(isolation _: isolated (any Actor)?) async throws(Base.Failure) -> Base.Element? {
            let current = production.take()
            let element = try await withTaskCancellationHandler { () async throws(Base.Failure) in
                try await current?.backlog.next()
            } onCancel: {
                current?.pump.cancel()
            }
            switch (Task.isCancelled, element) {
            case (false, let element?):
                production = current
                return element
            default: return nil
            }
        }
    }

    let source: Base
    let key: @Sendable (Base.Element) -> Key?
    let limit: Int

    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(production: Production(source, key: key, limit: limit)) }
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

extension AsyncSequence where Self: Sendable, Element: Sendable {
    public func results() -> some AsyncSequence<Result<Element, Failure>, Never> & Sendable { Results(base: self) }

    public func coalesced<Key: Hashable & Sendable>(by key: @escaping @Sendable (Element) -> Key?, limit: Int) -> some AsyncSequence<Element, Failure> & Sendable {
        Coalesced(source: self, key: key, limit: limit)
    }
}
