internal import Concurrency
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

    package static var stopped: HeldClock { HeldClock { _ in try await Task.waitForCancellation() } }

    public var now: ContinuousClock.Instant { instant.withLock(\.self) }

    public func advance(by duration: Duration) { instant.withLock { now in now += max(.zero, duration) } }

    public func sleep(until deadline: ContinuousClock.Instant, tolerance _: Duration?) async throws {
        try Task.checkCancellation()
        switch now.duration(to: deadline) {
        case ...Duration.zero: return
        case let remaining:
            let paused = await Result { try await pause(remaining) }
            try instant.withLock { now in
                try Task.checkCancellation()
                try paused.get()
                now = max(now, deadline)
            }
        }
    }
}
