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

private final class Backlog<Key: Hashable & Sendable, Element: Sendable>: Sendable {
    private enum Slot: Hashable, Sendable {
        case keyed(Key)
        case single(UInt64)
    }

    private let limit: Int
    private let waiting = Mutex<(elements: OrderedDictionary<Slot, Element>, singles: Int, nextID: UInt64)>(([:], 0, 0))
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

    func finish() { arrival.finish() }

    func next() async -> Element? {
        switch take() {
        case let element?: element
        case nil: await arrivals.compactMap { _ in self.take() }.first { _ in true } ?? take()
        }
    }

    private func take() -> Element? {
        waiting.withLock { waiting in
            let first = waiting.elements.isEmpty ? nil : waiting.elements.removeFirst()
            switch first?.key {
            case .single: waiting.singles -= 1
            case .keyed, nil: ()
            }
            return first?.value
        }
    }
}

private final class Pump: Sendable {
    private let task: Task<Void, Never>

    init(_ work: @escaping @Sendable () async -> Void) { task = Task { await work() } }

    deinit { task.cancel() }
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

extension AsyncSequence where Self: Sendable, Element: Sendable { public func results() -> some AsyncSequence<Result<Element, Failure>, Never> & Sendable { Results(base: self) } }

extension AsyncSequence where Self: Sendable, Element: Sendable, Failure == Never {
    public func coalesced<Key: Hashable & Sendable>(by key: @escaping @Sendable (Element) -> Key?, limit: Int) -> AsyncStream<Element> {
        let backlog = Backlog<Key, Element>(limit: limit)
        let pump = Pump { [self] in
            await forEach { element in backlog.insert(element, for: key(element)) }
            backlog.finish()
        }
        return AsyncStream(unfolding: {
            defer { withExtendedLifetime(pump) {} }
            return await backlog.next()
        })
    }
}
