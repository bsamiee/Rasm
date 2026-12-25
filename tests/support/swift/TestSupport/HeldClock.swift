internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class HeldClock: Clock {
    public let minimumResolution = Duration.zero
    private let instant: Mutex<ContinuousClock.Instant>
    private let pause: @Sendable (Duration) async throws -> Void

    public init(now: ContinuousClock.Instant = ContinuousClock().systemEpoch, pause: @escaping @Sendable (Duration) async throws -> Void = { _ in }) {
        instant = Mutex(now)
        self.pause = pause
    }

    public var now: ContinuousClock.Instant { instant.withLock(\.self) }

    public func advance(by duration: Duration) { instant.withLock { now in now += duration } }

    public func sleep(until deadline: ContinuousClock.Instant, tolerance _: Duration?) async throws {
        try await pause(now.duration(to: deadline))
        try Task.checkCancellation()
        instant.withLock { now in now = max(now, deadline) }
    }
}

