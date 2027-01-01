private import Dispatch
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Broadcast<Element: Sendable>: Sendable {
    private enum Removal: Sendable {
        case deferred(DispatchSerialQueue)
        case removed(Subscriber<Element>, stop: (@Sendable () -> Void)?)
    }

    private struct Subscribers: Sendable {
        var streams: [UInt: Subscriber<Element>] = [:]
        lazy var source = DispatchSerialQueue(label: String(reflecting: Broadcast.self))
        var starting: [UInt]?
        var stop: (@Sendable () -> Void)?

        mutating func add(_ stream: Subscriber<Element>, id: UInt, start: Bool) -> Bool {
            streams[id] = stream
            switch starting {
            case nil where start && stop == nil:
                starting = [id]
                return true
            case .some where source.isIsolatingCurrentContext() == true: starting?.append(id)
            default: break
            }
            return false
        }

        mutating func withdraw() -> Self {
            let dependent = (starting.take() ?? []).compactMap { id in streams.removeValue(forKey: id).map { (id, $0) } }
            return Self(streams: Dictionary(uniqueKeysWithValues: dependent))
        }

        mutating func remove(_ id: UInt, serialized: Bool) -> Removal? {
            switch streams.count {
            case 1 where !serialized && (starting != nil || stop != nil) && streams[id] != nil: .deferred(source)
            default: streams.removeValue(forKey: id).map { .removed($0, stop: streams.isEmpty ? stop.take() : nil) }
            }
        }
    }

    private enum Delivery: Sendable {
        case element(Element, Dictionary<UInt, Subscriber<Element>>.Values)
        case elements([Element], Dictionary<UInt, Subscriber<Element>>.Values)
        case finish(Subscribers)

        func send() {
            switch self {
            case .element(let element, let streams): streams.forEach { stream in stream.send(element) }
            case .elements(let elements, let streams): elements.forEach { element in streams.forEach { stream in stream.send(element) } }
            case .finish(var ended):
                ended.streams.values.forEach { stream in stream.finish() }
                switch ended.stop {
                case let stop?: ended.source.perform(stop)
                case nil: break
                }
            }
        }
    }

    private struct State: Sendable {
        var subscribers: Subscribers? = Subscribers()
        var deliveries = SerialQueue<Delivery>()

        var listeners: Dictionary<UInt, Subscriber<Element>>.Values? { subscribers?.streams.isEmpty == false ? subscribers?.streams.values : nil }
    }

    private let state = Mutex(State())
    private let next = Atomic<UInt>(0)

    public init() {}

    deinit { finish() }

    public var hasSubscribers: Bool { state.withLock { $0.listeners != nil } }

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

    public func stream<Key: Hashable & Sendable>(
        bufferingNewest capacity: Int, coalescingBy key: @escaping @Sendable (Element) -> Key?
    ) -> some AsyncSequence<(missed: Int, element: Element), Never> & Sendable {
        let (arrivals, arrival) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let backlog = Backlog<Key, Element>(capacity: capacity, arrival: arrival)
        add(
            Subscriber(
                send: { [weak backlog] element in backlog?.append(element, for: key(element)) }, finish: { arrival.finish() }, onTermination: { leave in arrival.onTermination = { _ in leave() } }))
        return AsyncStream<(missed: Int, element: Element)>(
            unfolding: {
                var iterator = arrivals.makeAsyncIterator()
                return await backlog.next(after: &iterator)
            }, onCancel: { [weak backlog] in backlog?.cancel() })
    }

    func add(_ subscriber: Subscriber<Element>, initial: [Element] = []) {
        initial.forEach(subscriber.send)
        _ = join(subscriber, start: false)
    }

    func add<Failure: Error>(_ subscriber: Subscriber<Element>, initial: [Element], source start: () throws(Failure) -> @Sendable () -> Void) throws(Failure) {
        initial.forEach(subscriber.send)
        try state.withLock { $0.subscribers?.source }?.perform { () throws(Failure) in
            do throws(Failure) {
                let stop: (@Sendable () -> Void)? = join(subscriber, start: true) ? try start() : nil
                stop.flatMap { stop in
                    state.withLock { held in
                        held.subscribers?.starting = nil
                        held.subscribers?.stop = stop
                        return held.subscribers == nil ? stop : nil
                    }
                }?()
            } catch {
                drain(state.withLock { held in (held.subscribers?.withdraw()).flatMap { held.deliveries.begin(.finish($0)) } })
                throw error
            }
        } ?? subscriber.finish()
    }

    private func join(_ subscriber: Subscriber<Element>, start: Bool) -> Bool {
        let id = next.add(1, ordering: .relaxed).oldValue
        subscriber.onTermination { [weak self] in self?.unsubscribe(id) }
        let starts = state.withLock { $0.subscribers?.add(subscriber, id: id, start: start) }
        (starts == nil ? subscriber : nil)?.finish()
        return starts ?? false
    }

    private func unsubscribe(_ id: UInt, serialized: Bool = false) {
        switch state.withLock({ $0.subscribers?.remove(id, serialized: serialized) }) {
        case .deferred(let queue)?: queue.async { [weak self] in self?.unsubscribe(id, serialized: true) }
        case .removed(let subscriber, let stop)?: withExtendedLifetime(subscriber) { stop?() }
        case nil: break
        }
    }

    public func yield(_ element: Element) { drain(state.withLock { held in held.listeners.flatMap { held.deliveries.begin(.element(element, $0)) } }) }

    public func finish() { drain(state.withLock { held in held.subscribers.take().flatMap { held.deliveries.begin(.finish($0)) } }) }

    public func enqueue(element: Element) -> (@Sendable () -> Void)? { enqueue { .element(element, $0) } }

    public func enqueue(_ elements: [Element]) -> (@Sendable () -> Void)? { elements.isEmpty ? nil : enqueue { .elements(elements, $0) } }

    private func enqueue(_ delivery: (Dictionary<UInt, Subscriber<Element>>.Values) -> Delivery) -> (@Sendable () -> Void)? {
        state.withLock { held in
            held.listeners.map { streams in
                held.deliveries.append(delivery(streams))
                return { @Sendable [self] in
                    var owns = false
                    drain(state.withLock { $0.deliveries.next(&owns) })
                }
            }
        }
    }

    private func drain(_ first: consuming Delivery?) {
        switch consume first {
        case nil: return
        case let delivery?: delivery.send()
        }
        var owns = true
        while let delivery = state.withLock({ $0.deliveries.next(&owns) }) { delivery.send() }
    }
}

struct Subscriber<Element: Sendable>: Sendable {
    let send: @Sendable (Element) -> Void
    let finish: @Sendable () -> Void
    let onTermination: @Sendable (@escaping @Sendable () -> Void) -> Void
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Subscriber {
    fileprivate init<Output: Sendable>(_ stream: AsyncStream<Output>.Continuation, project: @escaping @Sendable (Element) -> Output) {
        self.init(send: { element in stream.yield(project(element)) }, finish: { stream.finish() }, onTermination: { leave in stream.onTermination = { _ in leave() } })
    }
}

extension DispatchSerialQueue {
    fileprivate func perform<Failure: Error>(_ work: () throws(Failure) -> Void) throws(Failure) { try isIsolatingCurrentContext() == true ? work() : sync { Result(catching: work) }.get() }
}
