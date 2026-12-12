private import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class Broadcast<Element: Sendable>: Sendable {
    private struct Open {
        var nextID: UInt64 = 0
        var continuations: [UInt64: AsyncStream<Element>.Continuation] = [:]
        var stop: (@Sendable () -> Void)?

        mutating func subscribe<Failure: Error>(_ continuation: AsyncStream<Element>.Continuation, source start: () throws(Failure) -> (@Sendable () -> Void)?) throws(Failure) -> UInt64 {
            stop =
                switch stop {
                case let running?: running
                case nil: try start()
                }
            defer { nextID += 1 }
            continuations[nextID] = continuation
            return nextID
        }

        mutating func unsubscribe(_ id: UInt64) {
            continuations[id] = nil
            (continuations.isEmpty ? stop.take() : nil)?()
        }
    }

    private let state = Mutex<Open?>(Open())

    public init() {}

    deinit { finish() }

    public func stream(initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> AsyncStream<Element> {
        stream(initial: initial, bufferingPolicy: bufferingPolicy) { nil }
    }

    public func stream<Failure: Error>(
        initial: [Element] = [], bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, source start: () throws(Failure) -> (@Sendable () -> Void)?
    ) throws(Failure) -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        initial.forEach { value in continuation.yield(value) }
        switch try state.withLock({ held throws(Failure) in try held?.subscribe(continuation, source: start) }) {
        case let id?: continuation.onTermination = { [weak self] _ in self?.state.withLock { held in held?.unsubscribe(id) } }
        case nil: continuation.finish()
        }
        return stream
    }

    public func yield(_ value: Element) {
        let active = state.withLock { held in held?.continuations }
        active?.values.forEach { continuation in _ = continuation.yield(value) }
    }

    public func finish() {
        let active = state.withLock { held in held.take() }
        active?.stop?()
        active?.continuations.values.forEach { continuation in continuation.finish() }
    }
}
