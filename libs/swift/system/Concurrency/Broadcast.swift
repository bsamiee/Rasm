import Foundation
import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class Broadcast<Element: Sendable>: Sendable {
    // --- [STATE]

    private struct State {
        var subscribers: [UUID: AsyncStream<Element>.Continuation]? = [:]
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
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { state in state.subscribers?[id] = nil }
        }
        let outcome: (initial: Element?, finished: Bool) = state.withLock { state in
            guard state.subscribers != nil else { return (state.replay ? state.latest : nil, true) }
            state.subscribers?[id] = continuation
            return (state.replay ? state.latest : nil, false)
        }
        if let initial = outcome.initial { continuation.yield(initial) }
        if outcome.finished { continuation.finish() }
        return values
    }

    // --- [DELIVERY]

    package func yield(_ element: Element) {
        let continuations: [AsyncStream<Element>.Continuation] = state.withLock { state in
            guard let subscribers = state.subscribers else { return [] }
            if state.replay { state.latest = element }
            return Array(subscribers.values)
        }
        for continuation in continuations { continuation.yield(element) }
    }

    package func finish() {
        let continuations: [AsyncStream<Element>.Continuation] = state.withLock { state in
            guard let subscribers = state.subscribers else { return [] }
            state.subscribers = nil
            return Array(subscribers.values)
        }
        for continuation in continuations { continuation.finish() }
    }
}
