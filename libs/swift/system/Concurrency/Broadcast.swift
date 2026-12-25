private import Dispatch
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Broadcast<Element: Sendable>: Sendable {
    private struct Subscribers {
        var nextID: UInt64 = 0
        var streams: [UInt64: AsyncStream<Element>.Continuation] = [:]
        var stop: (@Sendable () -> Void)?

        mutating func add(_ stream: AsyncStream<Element>.Continuation) -> UInt64 {
            defer { nextID += 1 }
            streams[nextID] = stream
            return nextID
        }

        mutating func withdraw(from id: UInt64) -> [UInt64: AsyncStream<Element>.Continuation] {
            defer { (streams, stop) = (streams.filter { stream in stream.key < id }, nil) }
            return streams.filter { stream in stream.key >= id }
        }
    }

    private let subscribers = Mutex<Subscribers?>(Subscribers())
    private let sourceQueue = DispatchQueue(label: String(reflecting: Broadcast.self))
    private let sourceKey = DispatchSpecificKey<Void>()

    public init() { sourceQueue.setSpecific(key: sourceKey, value: ()) }

    deinit { finish() }

    // --- [SUBSCRIPTIONS]

    public var hasSubscribers: Bool { subscribers.withLock { held in held?.streams.isEmpty == false } }

    public func stream(initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        initial.forEach { element in continuation.yield(element) }
        switch subscribers.withLock({ held in held?.add(continuation) }) {
        case let id?: continuation.onTermination = { [weak self, sourceQueue] _ in sourceQueue.async { self?.unsubscribe(id) } }
        case nil: continuation.finish()
        }
        return stream
    }

    public func stream<Failure: Error>(
        initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, source start: () throws(Failure) -> @Sendable () -> Void
    ) throws(Failure) -> AsyncStream<Element> {
        func attach() throws(Failure) -> AsyncStream<Element> {
            let stream = stream(initial: initial, bufferingPolicy: bufferingPolicy)
            switch subscribers.withLock({ held in held.map(\.stop) }) {
            case .some(nil): try run(start)
            case .some(.some), nil: ()
            }
            return stream
        }
        return try DispatchQueue.getSpecific(key: sourceKey) == nil ? sourceQueue.sync { Result(catching: attach) }.get() : attach()
    }

    private func run<Failure: Error>(_ start: () throws(Failure) -> @Sendable () -> Void) throws(Failure) {
        let nextID = subscribers.withLock { held in
            held?.stop = {}
            return held?.nextID ?? 0
        }
        do throws(Failure) {
            let stop = try start()
            hold(stop)?()
        } catch {
            let joined = subscribers.withLock { held in held?.withdraw(from: nextID) }
            joined?.values.forEach { stream in stream.finish() }
            throw error
        }
    }

    private func hold(_ stop: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)? {
        subscribers.withLock { held in
            held?.stop = stop
            return held == nil ? stop : nil
        }
    }

    private func unsubscribe(_ id: UInt64) {
        let (stop, removed) = subscribers.withLock { held in
            let removed = held?.streams.removeValue(forKey: id)
            return (held?.streams.isEmpty == true ? held?.stop.take() : nil, removed)
        }
        withExtendedLifetime(removed) { stop?() }
    }

    // --- [DELIVERY]

    public func yield(_ element: Element) {
        let dropped = subscribers.withLock { held in held?.streams.values.compactMap { stream in stream.yield(element).dropped } }
        withExtendedLifetime(dropped) {}
    }

    public func finish() {
        let ended = subscribers.withLock { held in held.take() }
        ended?.streams.values.forEach { stream in stream.finish() }
        ended?.stop?()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AsyncStream.Continuation.YieldResult {
    fileprivate var dropped: Element? {
        switch self {
        case .dropped(let element): element
        default: nil
        }
    }
}
