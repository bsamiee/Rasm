import Foundation

// --- [SERVICES] --------------------------------------------------------------------------

@MainActor final class OverlayCountdown {
    private enum State {
        case paused(Duration)
        case running(SuspendingClock.Instant, Task<Void, Never>)
        case finished
    }

    private var state: State

    init(_ duration: Duration) {
        state = .paused(duration)
    }

    isolated deinit {
        cancel()
    }

    func resume(perform action: @escaping @MainActor () -> Void) {
        guard case .paused(let remaining) = state else { return }
        let deadline = SuspendingClock.now.advanced(by: remaining)
        state = .running(
            deadline,
            Task { @MainActor [weak self] in
                do {
                    try await SuspendingClock().sleep(until: deadline)
                    try Task.checkCancellation()
                    guard let self else { return }
                    state = .finished
                    action()
                } catch {}
            },
        )
    }

    func pause() {
        guard case .running(let deadline, let task) = state else { return }
        task.cancel()
        state = .paused(max(.zero, SuspendingClock.now.duration(to: deadline)))
    }

    func cancel() {
        if case .running(_, let task) = state { task.cancel() }
        state = .finished
    }
}

@MainActor final class OverlayReceipt<Value: Sendable> {
    private var result: Value?
    private var waiters: [UUID: AsyncStream<Value>.Continuation] = [:]

    func resolve(_ value: Value) {
        guard result == nil else { return }
        result = value
        let continuations = waiters.values
        waiters.removeAll()
        for continuation in continuations {
            continuation.yield(value)
            continuation.finish()
        }
    }

    func wait() async throws(CancellationError) -> Value {
        guard !Task.isCancelled else { throw CancellationError() }
        if let result { return result }

        let id = UUID()
        let (stream, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingNewest(1))
        waiters[id] = continuation
        defer { waiters[id] = nil }
        var iterator = stream.makeAsyncIterator()
        guard let value = await iterator.next(isolation: #isolation), !Task.isCancelled else { throw CancellationError() }
        return value
    }
}
