import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class Broadcast<Element: Sendable>: Sendable {
    // --- [STATE]

    private struct State {
        var subscribers: [UInt64: AsyncStream<Element>.Continuation]? = [:]
        var nextID: UInt64 = 0
        var latest: Element?
        let replay: Bool
    }

    private let state: Mutex<State>

    package init(replaying: Bool = false, initial: Element? = nil) {
        state = Mutex(State(latest: initial, replay: replaying || initial != nil))
    }

    deinit {
        finish()
    }

    // --- [SUBSCRIPTION]

    package var isFinished: Bool {
        state.withLock { state in state.subscribers == nil }
    }

    package var subscriberCount: Int {
        state.withLock { state in state.subscribers?.count ?? 0 }
    }

    package func stream(bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) -> AsyncStream<Element> {
        let (values, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        let id: UInt64? = state.withLock { state in
            if state.replay, let latest = state.latest { continuation.yield(latest) }
            guard state.subscribers != nil else { return nil }
            let id = state.nextID
            state.nextID &+= 1
            state.subscribers?[id] = continuation
            return id
        }
        guard let id else {
            continuation.finish()
            return values
        }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { state in state.subscribers?[id] = nil }
        }
        return values
    }

    // --- [DELIVERY]

    package func yield(_ element: Element) {
        state.withLock { state in
            guard let subscribers = state.subscribers else { return }
            if state.replay { state.latest = element }
            for continuation in subscribers.values { continuation.yield(element) }
        }
    }

    package func finish() {
        let continuations: [AsyncStream<Element>.Continuation] = state.withLock { state in
            state.subscribers.take().map { subscribers in Array(subscribers.values) } ?? []
        }
        for continuation in continuations { continuation.finish() }
    }
}
