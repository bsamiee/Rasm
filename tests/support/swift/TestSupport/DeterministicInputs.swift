internal import ConcurrencyExtras
package import Foundation
internal import Synchronization

// --- [CONSTANTS] -----------------------------------------------------------------------

extension Date { package static let testEpoch = Date(timeIntervalSince1970: 1_735_689_600) }

extension Locale { package static let testPOSIX = Locale(identifier: "en_US_POSIX") }

// --- [SERVICES] ------------------------------------------------------------------------

package final class ScheduledClock: Clock {
    private let instant = Mutex(ContinuousClock.now)
    private let wait: @Sendable (Duration) async throws -> Void

    package var now: ContinuousClock.Instant { instant.withLock { $0 } }
    package let minimumResolution = Duration.zero

    package init(wait: @escaping @Sendable (Duration) async throws -> Void = { _ in }) { self.wait = wait }

    package func advance(by duration: Duration) { instant.withLock { $0 = $0.advanced(by: max(.zero, duration)) } }

    package func sleep(until deadline: ContinuousClock.Instant, tolerance _: Duration?) async throws {
        try await wait(max(.zero, now.duration(to: deadline)))
        try Task.checkCancellation()
        instant.withLock { $0 = max($0, deadline) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Task where Success == Never, Failure == Never {
    package static func waitForCancellation() async throws(Swift.CancellationError) { do { try await Task.never() } catch { throw Swift.CancellationError() } }
}
