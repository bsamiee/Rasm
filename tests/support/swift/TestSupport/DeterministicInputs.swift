package import Foundation
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

extension Date { package static let testEpoch = Date(timeIntervalSince1970: 1_735_689_600) }

extension Locale { package static let testPOSIX = Locale(identifier: "en_US_POSIX") }

// --- [TYPES] ---------------------------------------------------------------------------

package final class ScheduledClock: Clock {
    private let instant: Mutex<ContinuousClock.Instant>
    private let wait: (@Sendable (Duration) async throws -> Void)?
    package let minimumResolution = Duration.zero

    package init(now: ContinuousClock.Instant = ContinuousClock().systemEpoch, wait: (@Sendable (Duration) async throws -> Void)? = nil) {
        instant = Mutex(now)
        self.wait = wait
    }

    package var now: ContinuousClock.Instant { instant.withLock { $0 } }

    package func advance(by duration: Duration) { instant.withLock { $0 = $0.advanced(by: max(.zero, duration)) } }

    package func sleep(until deadline: ContinuousClock.Instant, tolerance _: Duration?) async throws {
        try Task.checkCancellation()
        let pending = wait.flatMap { gate in
            let current = now
            return current < deadline ? (delay: current.duration(to: deadline), gate: gate) : nil
        }
        switch pending {
        case let operation?:
            do { try await operation.gate(operation.delay) } catch {
                try Task.checkCancellation()
                throw error
            }
        case nil: ()
        }
        try instant.withLock { held in
            try Task.checkCancellation()
            held = max(held, deadline)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Task where Success == Never, Failure == Never {
    package static func waitForCancellation() async throws(CancellationError) -> Never {
        var cancellation = AsyncStream<Never>.makeStream().stream.makeAsyncIterator()
        _ = await cancellation.next(isolation: #isolation)
        throw _Concurrency.CancellationError()
    }
}
