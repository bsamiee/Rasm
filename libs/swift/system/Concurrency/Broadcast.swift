private import Dispatch
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class Broadcast<Element: Sendable>: Sendable {
    private struct Subscribers {
        var nextID: UInt64 = 0
        var streams: [UInt64: AsyncStream<Element>.Continuation] = [:]
        var stop: (@Sendable () -> Void)?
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
        let id = subscribers.withLock { held -> UInt64? in
            defer { held?.nextID += 1 }
            _ = (held?.nextID).map { id in held?.streams[id] = continuation }
            return held?.nextID
        }
        switch id {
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
            let isRunning = subscribers.withLock { held in held.map { open in open.stop != nil } ?? true }
            _ = isRunning ? nil : try run(start)
            return stream
        }
        return try DispatchQueue.getSpecific(key: sourceKey) == nil ? sourceQueue.sync { Result(catching: attach) }.get() : attach()
    }

    private func run<Failure: Error>(_ start: () throws(Failure) -> @Sendable () -> Void) throws(Failure) {
        setStop {}
        do throws(Failure) {
            let stop = try start()
            (setStop(stop) ? nil : stop)?()
        } catch {
            setStop(nil)
            throw error
        }
    }

    @discardableResult private func setStop(_ stop: (@Sendable () -> Void)?) -> Bool {
        subscribers.withLock { held in
            held?.stop = stop
            return held != nil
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

    public func yield(_ element: Element) { _ = subscribers.withLock { held in held?.streams.values.map { stream in stream.yield(element) } } }

    public func finish() {
        let ended = subscribers.withLock { held in held.take() }
        ended?.streams.values.forEach { stream in stream.finish() }
        ended?.stop?()
    }
}
