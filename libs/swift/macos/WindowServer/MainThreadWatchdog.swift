internal import AsyncAlgorithms
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

public struct WatchdogPolicy: Hashable, Codable, Sendable {
    public let checkInterval: Duration
    public let stallThreshold: Duration

    public static let standard = Self(checkInterval: .milliseconds(250), stallThreshold: .milliseconds(500))

    public init(checkInterval: Duration = .milliseconds(250), stallThreshold: Duration = .milliseconds(500)) {
        self.checkInterval = max(.zero, checkInterval)
        self.stallThreshold = max(.zero, stallThreshold)
    }
}

public struct MainThreadStallSample: Equatable, Sendable {
    public let observedLatency: Duration
    public let threshold: Duration

    public init(observedLatency: Duration, threshold: Duration) {
        self.observedLatency = observedLatency
        self.threshold = threshold
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class MainThreadWatchdog: Sendable {
    // --- [CONSTANTS]

    public static let pointerAuthenticationAddressMask: UInt64 = 0x0000_7FFF_FFFF_FFFF

    // --- [STATE]

    private let policy: WatchdogPolicy
    private let probe: @Sendable () async -> Bool
    private let monitorTask = Mutex<Task<Void, Never>?>(nil)

    public init(
        policy: WatchdogPolicy = .standard,
        probe: @escaping @Sendable () async -> Bool = { await MainActor.run { true } },
    ) {
        self.policy = policy
        self.probe = probe
    }

    deinit {
        monitorTask.withLock { task in task.take()?.cancel() }
    }

    // --- [OPERATIONS]

    public static func stripPointerAuthentication(_ address: UInt64) -> UInt64 {
        address & pointerAuthenticationAddressMask
    }

    public func samples<C: Clock<Duration> & Sendable>(clock: C = ContinuousClock()) -> AsyncStream<MainThreadStallSample> {
        let (stream, continuation) = AsyncStream<MainThreadStallSample>.makeStream(bufferingPolicy: .bufferingNewest(8))
        let task = Task { [policy, probe] in
            for await _ in AsyncTimerSequence(interval: policy.checkInterval, clock: clock) {
                guard !Task.isCancelled else { break }
                let start = clock.now
                let responsive = await probe()
                guard responsive, !Task.isCancelled else { continue }
                let elapsed = start.duration(to: clock.now)
                if elapsed >= policy.stallThreshold {
                    continuation.yield(MainThreadStallSample(observedLatency: elapsed, threshold: policy.stallThreshold))
                }
            }
            continuation.finish()
        }
        monitorTask.withLock { current in
            current?.cancel()
            current = task
        }
        continuation.onTermination = { [weak self] _ in
            task.cancel()
            self?.monitorTask.withLock { current in
                if current == task { current = nil }
            }
        }
        return stream
    }

    public func stop() {
        monitorTask.withLock { current in current.take()?.cancel() }
    }
}
