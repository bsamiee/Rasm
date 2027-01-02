internal import AsyncAlgorithms
internal import Concurrency
internal import Desktop
internal import Encoding

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Clock where Duration == Swift.Duration {
    func pollingInterval(_ requested: Duration = .zero, on display: Display.ID = .main) -> Duration {
        max(minimumResolution, requested > .zero ? requested : display.mode?.refreshInterval ?? minimumResolution)
    }

    func poll<Value: Sendable>(until deadline: Instant, every interval: Duration, _ read: @escaping @Sendable () async throws(WindowServerError) -> Value?) async throws(WindowServerError) -> Value? {
        try await Task.withDeadline(at: deadline, clock: self) { () async throws(WindowServerError) in
            let ticks = chain(CollectionOfOne(()).async, AsyncTimerSequence(interval: pollingInterval(interval), clock: self).map { _ in () })
            return try await ticks.map { _ in await Result(catching: read) }.first { outcome in
                switch outcome {
                case .success(nil): false
                case .success(.some), .failure: true
                }
            }?.get()
        }.flatMap(\.self)
    }

    @concurrent func settled<Value: Sendable>(until deadline: Instant, by observation: @escaping @Sendable () throws(WindowServerError) -> Value?) async throws(WindowServerError) -> Value {
        let remaining = now.duration(to: deadline)
        switch try await remaining > .zero ? poll(until: deadline, every: min(pollingInterval(), remaining), observation) : nil {
        case let observed?: return observed
        case nil: return try WindowServerError.require(observation(), or: .unansweredMayHaveRun)
        }
    }

    func settled<Value: Sendable>(within timeout: Duration, by observation: @escaping @Sendable () throws(WindowServerError) -> Value?) async throws(WindowServerError) -> Value {
        try await settled(until: now.advanced(by: max(.zero, timeout)), by: observation)
    }

    func confirm(within timeout: Duration, by isObserved: @escaping @Sendable () -> Bool) async throws(WindowServerError) { _ = try await settled(within: timeout) { isObserved() ? true : nil } }
}
