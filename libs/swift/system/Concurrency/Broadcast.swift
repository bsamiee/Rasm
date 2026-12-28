private import Dispatch
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Broadcast<Element: Sendable>: Sendable {
    private struct Subscriber: Sendable {
        let send: @Sendable (Element) -> Void
        let finish: @Sendable () -> Void
    }

    private struct Subscribers: Sendable {
        var nextID: UInt64 = 0
        var streams: [UInt64: Subscriber] = [:]
        var stop: (@Sendable () -> Void)?

        mutating func add(_ stream: Subscriber, source: Bool) -> (id: UInt64, start: UInt64?) {
            defer { nextID += 1 }
            streams[nextID] = stream
            switch (source, stop) {
            case (true, nil):
                stop = {}
                return (nextID, nextID)
            default: return (nextID, nil)
            }
        }

        mutating func withdraw(from id: UInt64) -> [Subscriber] {
            stop = nil
            return (id..<nextID).compactMap { streams.removeValue(forKey: $0) }
        }
    }

    private enum Delivery: Sendable {
        case element(Element, Dictionary<UInt64, Subscriber>.Values)
        case batch([Element], Dictionary<UInt64, Subscriber>.Values)
        case finish(Subscribers)

        func send() {
            switch self {
            case .element(let element, let streams): streams.forEach { stream in stream.send(element) }
            case .batch(let elements, let streams): elements.forEach { element in Delivery.element(element, streams).send() }
            case .finish(let ended):
                ended.streams.values.forEach { stream in stream.finish() }
                ended.stop?()
            }
        }
    }

    private struct State {
        var subscribers: Subscribers? = Subscribers()
        var pending: [Delivery]?

        mutating func enqueue(_ delivery: Delivery) -> Delivery? {
            switch pending {
            case nil:
                pending = []
                return delivery
            case .some:
                pending?.append(delivery)
                return nil
            }
        }

        mutating func takeBatch() -> [Delivery]? {
            switch pending?.isEmpty {
            case false?: return exchange(&pending, with: [])
            default:
                pending = nil
                return nil
            }
        }
    }

    private let state = Mutex(State())
    private let sourceQueue = DispatchQueue(label: String(reflecting: Broadcast.self))
    private let sourceKey = DispatchSpecificKey<Void>()

    public init() { sourceQueue.setSpecific(key: sourceKey, value: ()) }

    deinit { finish() }

    // --- [SUBSCRIPTIONS]

    public var hasSubscribers: Bool { state.withLock { held in held.subscribers?.streams.isEmpty == false } }

    public func stream(initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> AsyncStream<Element> {
        subscribe(initial, bufferingPolicy, source: false, project: \.self).stream
    }

    public func stream(bufferingNewest capacity: Int) -> some AsyncSequence<(missed: Int, element: Element), Never> & Sendable {
        let issued = Atomic(0)
        let expected = Atomic(0)
        let (stream, _) = subscribe([], .bufferingNewest(max(1, capacity)), source: false) { element in (index: issued.wrappingAdd(1, ordering: .relaxed).oldValue, element: element) }
        return stream.prefix { _ in !Task.isCancelled }.map { @Sendable item in (missed: item.index &- expected.exchange(item.index &+ 1, ordering: .relaxed), element: item.element) }
    }

    private func subscribe<Output: Sendable>(
        _ initial: [Element], _ bufferingPolicy: AsyncStream<Output>.Continuation.BufferingPolicy, source: Bool, project: @escaping @Sendable (Element) -> Output
    ) -> (stream: AsyncStream<Output>, start: UInt64?) {
        let (stream, continuation) = AsyncStream<Output>.makeStream(bufferingPolicy: bufferingPolicy)
        let subscriber = Subscriber(send: { element in continuation.yield(project(element)) }, finish: { continuation.finish() })
        initial.forEach(subscriber.send)
        let subscription = state.withLock { held in held.subscribers?.add(subscriber, source: source) }
        switch subscription {
        case (let id, _)?: continuation.onTermination = { [weak self, sourceQueue] _ in sourceQueue.async { self?.unsubscribe(id) } }
        case nil: continuation.finish()
        }
        return (stream, subscription?.start)
    }

    public func stream<Failure: Error>(
        initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, source start: () throws(Failure) -> @Sendable () -> Void
    ) throws(Failure) -> AsyncStream<Element> {
        func attach() throws(Failure) -> AsyncStream<Element> {
            let (stream, reservation) = subscribe(initial, bufferingPolicy, source: true, project: \.self)
            switch reservation {
            case nil: return stream
            case let id?:
                do throws(Failure) {
                    let stop = try start()
                    state.withLock { held in
                        held.subscribers?.stop = stop
                        return held.subscribers == nil ? stop : nil
                    }?()
                    return stream
                } catch {
                    state.withLock { held in held.subscribers?.withdraw(from: id) }?.forEach { stream in stream.finish() }
                    throw error
                }
            }
        }
        return try DispatchQueue.getSpecific(key: sourceKey) == nil ? sourceQueue.sync { Result(catching: attach) }.get() : attach()
    }

    private func unsubscribe(_ id: UInt64) {
        let (stop, removed) = state.withLock { held in
            let removed = held.subscribers?.streams.removeValue(forKey: id)
            return (held.subscribers?.streams.isEmpty == true ? held.subscribers?.stop.take() : nil, removed)
        }
        withExtendedLifetime(removed) { stop?() }
    }

    // --- [DELIVERY]

    public func yield(_ element: Element) { _ = enqueue { subscribers in subscribers.map { .element(element, $0.streams.values) } }.map(deliver) }

    public func finish() { _ = enqueue { subscribers in subscribers.take().map(Delivery.finish) }.map(deliver) }

    package func enqueue(_ elements: [Element]) -> (@Sendable () -> Void)? {
        switch elements.isEmpty {
        case true: return nil
        case false: return enqueue { subscribers in subscribers.map { .batch(elements, $0.streams.values) } }.map { first in { @Sendable in self.deliver(first) } }
        }
    }

    private func enqueue(_ emission: (inout Subscribers?) -> Delivery?) -> Delivery? { state.withLock { held in emission(&held.subscribers).flatMap { held.enqueue($0) } } }

    private func deliver(_ first: Delivery) {
        first.send()
        AnyIterator { self.state.withLock { $0.takeBatch() } }.forEach { batch in batch.forEach { $0.send() } }
    }
}
