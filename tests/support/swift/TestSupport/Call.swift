internal import Synchronization
internal import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public struct Call<Input: Sendable, Output: Sendable>: Sendable {
    public let input: Input
    private let reply: AsyncStream<Result<Output, any Error>>.Continuation

    public func answer(_ output: Output) { reply.yield(.success(output)) }
    public func refuse(_ failure: any Error) { reply.yield(.failure(failure)) }

    public static func held() -> (calls: AsyncStream<Self>, dependency: @Sendable (Input) async throws -> Output) {
        let (calls, call) = AsyncStream<Self>.makeStream()
        let dependency: @Sendable (Input) async throws -> Output = { input in
            let (replies, reply) = AsyncStream<Result<Output, any Error>>.makeStream()
            call.yield(Self(input: input, reply: reply))
            let outcome = await replies.first { _ in true }
            try Task.checkCancellation()
            return try #require(outcome, "The call for \(input) was dropped unanswered").get()
        }
        return (calls, dependency)
    }
}

extension Call where Output == Void { public func answer() { answer(()) } }

public final class HeldClock: Clock {
    public let minimumResolution = Duration.zero
    private let instant: Mutex<ContinuousClock.Instant>
    private let pause: @Sendable (Duration) async throws -> Void

    public init(now: ContinuousClock.Instant = ContinuousClock().systemEpoch, pause: @escaping @Sendable (Duration) async throws -> Void) {
        instant = Mutex(now)
        self.pause = pause
    }

    public var now: ContinuousClock.Instant { instant.withLock(\.self) }

    public func advance(by duration: Duration) { instant.withLock { now in now += duration } }

    public func sleep(until deadline: ContinuousClock.Instant, tolerance _: Duration?) async throws {
        try await pause(now.duration(to: deadline))
        instant.withLock { now in now = max(now, deadline) }
    }
}
