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

    private struct Pending {
        var elements: OrderedDictionary<Slot, Element> = [:]
        var singles = 0
        var nextID: UInt64 = 0
        var space: Deferred<Void, Never>?
        var failure: Failure?
    }

    private let limit: Int
    private let waiting = Mutex(Pending())
    private let arrivals: AsyncStream<Void>
    private let arrival: AsyncStream<Void>.Continuation

    init(limit: Int) {
        self.limit = limit
        (arrivals, arrival) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func insert(_ element: Element, for key: Key?) async {
        let (replaced, wake, space) = waiting.withLock { waiting -> (Element?, Bool, Deferred<Void, Never>?) in
            let wake = waiting.elements.isEmpty
            switch key {
            case let key?:
                let replaced = waiting.elements.removeValue(forKey: .keyed(key))
                waiting.elements[.keyed(key)] = element
                return (replaced, wake, nil)
            case nil:
                (waiting.singles, waiting.nextID) = (waiting.singles + 1, waiting.nextID + 1)
                waiting.elements[.single(waiting.nextID)] = element
                waiting.space = waiting.singles >= limit ? Deferred() : nil
                return (nil, wake, waiting.space)
            }
        }
        extendLifetime(replaced)
        switch wake {
        case true: arrival.yield()
        case false: ()
        }
        _ = await space?.outcome()
    }

    func finish(throwing failure: Failure?) {
        waiting.withLock { waiting in waiting.failure = failure }
        arrival.finish()
    }

    func next() async -> Result<Element, Failure>? {
        switch take() {
        case let ready?: ready
        case nil: await arrivals.compactMap { _ in self.take() }.first { _ in true } ?? take()
        }
    }

    private func take() -> Result<Element, Failure>? {
        let (outcome, space) = waiting.withLock { waiting -> (Result<Element, Failure>?, Deferred<Void, Never>?) in
            switch waiting.elements.isEmpty {
            case true: return (waiting.failure.take().map(Result.failure), nil)
            case false: break
            }
            switch waiting.elements.removeFirst() {
            case (.single, let value):
                waiting.singles -= 1
                return (.success(value), waiting.space.take())
            case (.keyed, let value): return (.success(value), nil)
            }
        }
        space?.resolve()
        return outcome
    }
}

private struct Coalesced<Base: AsyncSequence & Sendable, Key: Hashable & Sendable>: AsyncSequence, Sendable where Base.Element: Sendable {
    fileprivate final class Production: Sendable {
        let backlog: Backlog<Key, Base.Element, Base.Failure>
        let pump: Task<Void, Never>

        init(_ sequence: Coalesced) {
            let backlog = Backlog<Key, Base.Element, Base.Failure>(limit: sequence.limit)
            self.backlog = backlog
            pump = Task {
                do throws(Base.Failure) {
                    var source = sequence.source.makeAsyncIterator()
                    while !Task.isCancelled, let element = try await source.next(isolation: nil), !Task.isCancelled { await backlog.insert(element, for: sequence.key(element)) }
                    backlog.finish(throwing: nil)
                } catch { backlog.finish(throwing: error) }
            }
        }

        deinit { pump.cancel() }
    }

    enum AsyncIterator: AsyncIteratorProtocol {
        case idle(Coalesced)
        case running(Production)
        case finished

        mutating func next(isolation _: isolated (any Actor)?) async throws(Base.Failure) -> Base.Element? {
            let current: Production
            switch (Task.isCancelled, exchange(&self, with: .finished)) {
            case (false, .idle(let sequence)): current = Production(sequence)
            case (false, .running(let production)): current = production
            default: return nil
            }
            let outcome = await withTaskCancellationHandler {
                await current.backlog.next()
            } onCancel: {
                current.pump.cancel()
            }
            switch (Task.isCancelled, outcome) {
            case (false, .success(let element)?):
                self = .running(current)
                return element
            case (false, .failure(let failure)?): throw failure
            default: return nil
            }
        }
    }

    let source: Base
    let key: @Sendable (Base.Element) -> Key?
    let limit: Int

    func makeAsyncIterator() -> AsyncIterator { .idle(self) }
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
