package import Concurrency
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class HeldClock: Clock {
    public let minimumResolution = Duration.zero
    private let instant: Mutex<ContinuousClock.Instant>
    private let readStep: Duration
    private let pause: @Sendable (Duration) async throws -> Void

    public init(now: ContinuousClock.Instant = ContinuousClock().systemEpoch, readStep: Duration = .zero, pause: @escaping @Sendable (Duration) async throws -> Void = { _ in }) {
        instant = Mutex(now)
        self.readStep = max(.zero, readStep)
        self.pause = pause
    }

    package static var stopped: HeldClock { passing([]) }

    package static func passing(_ durations: Set<Duration>, after event: Deferred<Void, Never>? = nil) -> HeldClock {
        let stopped = Deferred<Void, Never>()
        return HeldClock { duration in try await (durations.contains(duration) ? event : stopped)?.value() }
    }

    public var now: ContinuousClock.Instant {
        instant.withLock { now in
            defer { now += readStep }
            return now
        }
    }

    public func advance(by duration: Duration) { instant.withLock { now in now += max(.zero, duration) } }

    public func sleep(until deadline: ContinuousClock.Instant, tolerance _: Duration?) async throws {
        try Task.checkCancellation()
        switch now.duration(to: deadline) {
        case ...Duration.zero: return
        case let remaining:
            do { try await pause(remaining) } catch where Task.isCancelled { throw CancellationError() }
            try instant.withLock { now in
                try Task.checkCancellation()
                now = max(now, deadline)
            }
        }
    }
}
