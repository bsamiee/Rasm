private import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class Broadcast<Element: Sendable>: Sendable {
    private struct Open {
        var nextID: UInt64 = 0
        var continuations: [UInt64: AsyncStream<Element>.Continuation] = [:]
    }

    private let state = Mutex<Open?>(Open())

    public init() {}

    deinit { finish() }

    public func stream(
        initial: Element? = nil,
        bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded,
    ) -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        _ = initial.map { value in continuation.yield(value) }
        let id = state.withLock { held -> UInt64? in
            guard var open = held.take() else { return nil }
            let id = open.nextID
            open.nextID += 1
            open.continuations[id] = continuation
            held = open
            return id
        }
        switch id {
            case .some(let id):
                continuation.onTermination = { [weak self] _ in
                    self?.state.withLock { held in _ = held?.continuations.removeValue(forKey: id) }
                }
            case nil:
                continuation.finish()
        }
        return stream
    }

    public func yield(_ value: Element) {
        let active = state.withLock { held in held?.continuations }
        active?.values.forEach { continuation in _ = continuation.yield(value) }
    }

    public func finish() {
        let active = state.withLock { held in held.take() }
        active?.continuations.values.forEach { continuation in continuation.finish() }
    }
}
