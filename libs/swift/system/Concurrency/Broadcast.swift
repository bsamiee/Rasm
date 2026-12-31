private import Dispatch
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Broadcast<Element: Sendable>: Sendable {
    private struct Subscribers: Sendable {
        var streams: [UInt: Subscriber<Element>] = [:]
        var starting: [UInt]?
        var stop: (@Sendable () -> Void)?

        mutating func add(_ stream: Subscriber<Element>, id: UInt, source: Bool, recursive: Bool) -> Bool {
            streams[id] = stream
            let starts = source && starting == nil && stop == nil
            switch (starts, recursive) {
            case (true, _): starting = [id]
            case (_, true): starting?.append(id)
            default: break
            }
            return starts
        }

        mutating func withdraw() -> [Subscriber<Element>] {
            let dependent = starting.take() ?? []
            return dependent.compactMap { id in streams.removeValue(forKey: id) }
        }
    }

    private enum Delivery: Sendable {
        case elements([Element], Dictionary<UInt, Subscriber<Element>>.Values)
        case finish(Subscribers)
    }

    private struct State: Sendable {
        var subscribers: Subscribers? = Subscribers()
        var deliveries = SerialQueue<Delivery>()

        mutating func install(_ stop: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
            subscribers?.starting = nil
            subscribers?.stop = stop
            return subscribers == nil ? stop : nil
        }
    }

    private let state = Mutex(State())
    private let next = Atomic<UInt>(0)
    private let sourceQueue = DispatchQueue(label: String(reflecting: Broadcast.self))
    private let sourceKey = DispatchSpecificKey<Void>()

    public init() { sourceQueue.setSpecific(key: sourceKey, value: ()) }

    deinit { state.withLock { held in held.subscribers.take() }.map { ended in deliver(.finish(ended)) } }

    public var hasSubscribers: Bool { state.withLock { held in held.subscribers?.streams.isEmpty == false } }

    private var isOnSourceQueue: Bool { DispatchQueue.getSpecific(key: sourceKey) != nil }

    // --- [STREAMS]

    public func stream(initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        add(Subscriber(continuation, project: \.self), initial: initial)
        return stream
    }

    public func stream<Failure: Error>(
        initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, source start: () throws(Failure) -> @Sendable () -> Void
    ) throws(Failure) -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        try add(Subscriber(continuation, project: \.self), initial: initial, source: start)
        return stream
    }

    public func stream(bufferingNewest capacity: Int) -> some AsyncSequence<(missed: Int, element: Element), Never> & Sendable {
        let issued = Atomic<UInt>(0)
        let expected = Atomic<UInt>(0)
        let (stream, continuation) = AsyncStream<(index: UInt, element: Element)>.makeStream(bufferingPolicy: .bufferingNewest(max(1, capacity)))
        add(Subscriber(continuation) { element in (issued.wrappingAdd(1, ordering: .relaxed).oldValue, element) })
        return stream.prefix { _ in !Task.isCancelled }.map { @Sendable item in (missed: Int(clamping: item.index &- expected.exchange(item.index &+ 1, ordering: .relaxed)), element: item.element) }
    }

    package func stream<Key: Hashable & Sendable>(
        bufferingNewest capacity: Int, coalescingBy key: @escaping @Sendable (Element) -> Key?
    ) -> some AsyncSequence<(missed: Int, element: Element), Never> & Sendable {
        let (arrivals, arrival) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let backlog = Backlog<Key, Element>(capacity: capacity)
        add(
            Subscriber(
                send: { [weak backlog] element in
                    backlog?.append(element, for: key(element))
                    arrival.yield()
                }, finish: { arrival.finish() }, onTermination: { leave in arrival.onTermination = { _ in leave() } }))
        return AsyncStream<(missed: Int, element: Element)>(
            unfolding: {
                var iterator = arrivals.makeAsyncIterator()
                return await backlog.next(after: &iterator)
            },
            onCancel: {
                backlog.cancel()
                arrival.finish()
            })
    }

    // --- [SUBSCRIPTIONS]

    func add(_ subscriber: Subscriber<Element>, initial: [Element] = []) { _ = join(subscriber, initial, source: false) }

    func add<Failure: Error>(_ subscriber: Subscriber<Element>, initial: [Element], source start: () throws(Failure) -> @Sendable () -> Void) throws(Failure) {
        try onSourceQueue { () throws(Failure) in
            let starts = join(subscriber, initial, source: true)
            do throws(Failure) {
                let stop: (@Sendable () -> Void)? = starts ? try start() : nil
                stop.flatMap { stop in state.withLock { held in held.install(stop) } }?()
            } catch {
                state.withLock { held in held.subscribers?.withdraw() }?.forEach { stream in stream.finish() }
                throw error
            }
        }
    }

    private func join(_ subscriber: Subscriber<Element>, _ initial: [Element], source: Bool) -> Bool {
        initial.forEach(subscriber.send)
        let id = next.wrappingAdd(1, ordering: .relaxed).oldValue
        subscriber.onTermination { [weak self, sourceQueue] in sourceQueue.async { self?.unsubscribe(id) } }
        let recursive = isOnSourceQueue
        let starts = state.withLock { held in held.subscribers?.add(subscriber, id: id, source: source, recursive: recursive) }
        (starts == nil ? subscriber : nil)?.finish()
        return starts ?? false
    }

    private func onSourceQueue<Value, Failure: Error>(_ work: () throws(Failure) -> Value) throws(Failure) -> Value { try isOnSourceQueue ? work() : sourceQueue.sync { Result(catching: work) }.get() }

    private func unsubscribe(_ id: UInt) {
        let (stop, removed) = state.withLock { held in
            let removed = held.subscribers?.streams.removeValue(forKey: id)
            return (held.subscribers?.streams.isEmpty == true ? held.subscribers?.stop.take() : nil, removed)
        }
        withExtendedLifetime(removed) { stop?() }
    }

    // --- [DELIVERY]

    public func yield(_ element: Element) { enqueue([element])?() }

    public func finish() { enqueue { subscribers in subscribers.take().map(Delivery.finish) }?() }

    package func enqueue(_ elements: [Element]) -> (@Sendable () -> Void)? { elements.isEmpty ? nil : enqueue { subscribers in subscribers.map { held in .elements(elements, held.streams.values) } } }

    private func enqueue(_ emission: (inout Subscribers?) -> Delivery?) -> (@Sendable () -> Void)? {
        let admitted: Void? = state.withLock { held in emission(&held.subscribers).map { delivery in held.deliveries.append(delivery) } }
        return admitted.map { _ in { @Sendable in sequence(state: false) { owns in self.state.withLock { held in held.deliveries.next(&owns) } }.forEach(self.deliver) } }
    }

    private func deliver(_ delivery: Delivery) {
        switch delivery {
        case .elements(let elements, let streams): elements.forEach { element in streams.forEach { stream in stream.send(element) } }
        case .finish(let ended):
            ended.streams.values.forEach { stream in stream.finish() }
            onSourceQueue { ended.stop?() }
        }
    }
}

struct Subscriber<Element: Sendable>: Sendable {
    let send: @Sendable (Element) -> Void
    let finish: @Sendable () -> Void
    let onTermination: @Sendable (@escaping @Sendable () -> Void) -> Void
}

extension Subscriber {
    fileprivate init<Output: Sendable>(_ stream: AsyncStream<Output>.Continuation, project: @escaping @Sendable (Element) -> Output) {
        self.init(send: { element in stream.yield(project(element)) }, finish: { stream.finish() }, onTermination: { leave in stream.onTermination = { _ in leave() } })
    }
}
