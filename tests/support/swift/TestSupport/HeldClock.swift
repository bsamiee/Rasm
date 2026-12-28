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

    public var now: ContinuousClock.Instant { instant.withLock(\.self) }

    public func advance(by duration: Duration) { instant.withLock { now in now += max(.zero, duration) } }

    public func sleep(until deadline: ContinuousClock.Instant, tolerance _: Duration?) async throws {
        try Task.checkCancellation()
        switch now.duration(to: deadline) {
        case ...Duration.zero: return
        case let remaining:
            try await pause(remaining)
            try instant.withLock { now in
                try Task.checkCancellation()
                now = max(now, deadline)
            }
        }
    }
}

extension Task where Success == Never, Failure == Never { package static func waitForCancellation() async throws(CancellationError) -> Never { try await Deferred<Never, Never>().value() } }
