private import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class Broadcast<Element: Sendable>: Sendable {
    private struct Open {
        var nextID: UInt64 = 0
        var continuations: [UInt64: AsyncStream<Element>.Continuation] = [:]
        var stop: (@Sendable () -> Void)?
    }

    private let state = Mutex<Open?>(Open())

    public init() {}

    deinit { finish() }

    public func stream(initial: Element? = nil, bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> AsyncStream<Element> {
        stream(initial: initial, bufferingPolicy: bufferingPolicy) { nil }
    }

    public func stream<Failure: Error>(
        initial: Element? = nil, bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded, source start: () throws(Failure) -> (@Sendable () -> Void)?
    ) throws(Failure) -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        _ = initial.map { value in continuation.yield(value) }
        let id = try state.withLock { held throws(Failure) -> UInt64? in
            guard var open = held.take() else { return nil }
            defer { held = open }
            if open.stop == nil { open.stop = try start() }
            let id = open.nextID
            open.nextID += 1
            open.continuations[id] = continuation
            return id
        }
        switch id {
        case .some(let id):
            continuation.onTermination = { [weak self] _ in
                self?.state.withLock { held in
                    held?.continuations[id] = nil
                    if held?.continuations.isEmpty == true { held?.stop.take()?() }
                }
            }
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
