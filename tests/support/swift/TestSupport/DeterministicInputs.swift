package import Foundation
internal import Synchronization

// --- [CONSTANTS] -----------------------------------------------------------------------

extension Date { package static let testEpoch = Date(timeIntervalSince1970: 1_735_689_600) }

extension Locale { package static let testPOSIX = Locale(identifier: "en_US_POSIX") }

// --- [SERVICES] ------------------------------------------------------------------------

package final class ScheduledClock: Clock {
    private let instant: Mutex<ContinuousClock.Instant>
    private let wait: (@Sendable (Duration) async throws -> Void)?

    package var now: ContinuousClock.Instant { instant.withLock { $0 } }
    package let minimumResolution = Duration.zero

    package init(now: ContinuousClock.Instant = ContinuousClock().systemEpoch, wait: (@Sendable (Duration) async throws -> Void)? = nil) {
        instant = Mutex(now)
        self.wait = wait
    }

    package func advance(by duration: Duration) { instant.withLock { $0 = $0.advanced(by: max(.zero, duration)) } }

    package func sleep(until deadline: ContinuousClock.Instant, tolerance _: Duration?) async throws {
        if let wait {
            try Task.checkCancellation()
            let current = now
            guard current < deadline else { return }
            do { try await wait(current.duration(to: deadline)) } catch {
                try Task.checkCancellation()
                throw error
            }
        }
        try instant.withLock { current in
            try Task.checkCancellation()
            current = max(current, deadline)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Task where Success == Never, Failure == Never {
    package static func waitForCancellation() async throws(CancellationError) -> Never {
        if !Task.isCancelled {
            var cancellation = AsyncStream<Never>.makeStream().stream.makeAsyncIterator()
            _ = await cancellation.next(isolation: #isolation)
        }
        throw CancellationError()
    }
}
