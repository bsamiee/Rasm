private import Dispatch
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Broadcast<Element: Sendable>: Sendable {
    private struct Subscribers: Sendable {
        var nextID: UInt64 = 0
        var streams: [UInt64: AsyncStream<Element>.Continuation] = [:]
        var stop: (@Sendable () -> Void)?

        mutating func add(_ stream: AsyncStream<Element>.Continuation, source: Bool) -> (id: UInt64, start: UInt64?) {
            defer { nextID += 1 }
            streams[nextID] = stream
            switch (source, stop) {
            case (true, nil):
                stop = {}
                return (nextID, nextID)
            default: return (nextID, nil)
            }
        }

        mutating func withdraw(from id: UInt64) -> [AsyncStream<Element>.Continuation] {
            stop = nil
            return (id..<nextID).compactMap { streams.removeValue(forKey: $0) }
        }
    }

    private enum Delivery: Sendable {
        case element(Element, Dictionary<UInt64, AsyncStream<Element>.Continuation>.Values)
        case finish(Subscribers)

        func send() {
            switch self {
            case .element(let element, let streams): streams.forEach { stream in stream.yield(element) }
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
        subscribe(initial, bufferingPolicy, source: false).stream
    }

    private func subscribe(_ initial: [Element], _ bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy, source: Bool) -> (stream: AsyncStream<Element>, start: UInt64?) {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        initial.forEach { element in continuation.yield(element) }
        let subscription = state.withLock { held in held.subscribers?.add(continuation, source: source) }
        switch subscription {
        case let (id, _)?: continuation.onTermination = { [weak self, sourceQueue] _ in sourceQueue.async { self?.unsubscribe(id) } }
        case nil: continuation.finish()
        }
        return (stream, subscription?.start)
    }

    public func stream<Failure: Error>(
        initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, source start: () throws(Failure) -> @Sendable () -> Void
    ) throws(Failure) -> AsyncStream<Element> {
        func attach() throws(Failure) -> AsyncStream<Element> {
            let (stream, reservation) = subscribe(initial, bufferingPolicy, source: true)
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

    public func yield(_ element: Element) { deliver { subscribers in subscribers.map { .element(element, $0.streams.values) } } }

    public func finish() { deliver { subscribers in subscribers.take().map(Delivery.finish) } }

    private func deliver(_ emission: (inout Subscribers?) -> Delivery?) {
        let first = state.withLock { held in emission(&held.subscribers).flatMap { held.enqueue($0) } }
        switch first {
        case nil: return
        case let delivery?: delivery.send()
        }
        AnyIterator { self.state.withLock { $0.takeBatch() } }.forEach { batch in batch.forEach { $0.send() } }
    }
}
