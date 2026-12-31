internal import CoreGraphics
internal import Darwin
internal import Testing

@testable internal import Pointer

// --- [FIXTURES] ------------------------------------------------------------------------

private let readings: [(timestamp: CGEventTimestamp, now: Duration, timebase: (numerator: UInt32, denominator: UInt32)?, uptime: Duration)] = [
    (1_000_000_000_000, .seconds(1_000), (125, 3), .seconds(1_000)), (24_000_000_000, .seconds(1_000), (125, 3), .seconds(1_000)),
    (24_006_000_000, .seconds(1_000), (125, 3), .milliseconds(1_000_250)), (999_750_000_000, .seconds(1_000), (125, 3), .milliseconds(999_750)),
    (.max, .seconds(1_000), (125, 3), .nanoseconds(UInt64.max)), (10, .nanoseconds(15), (2, 1), .nanoseconds(10)), (10, .nanoseconds(16), (2, 1), .nanoseconds(20)),
    (10, .nanoseconds(16), (0, 1), .nanoseconds(10)), (10, .nanoseconds(16), (2, 0), .nanoseconds(10)), (10, .nanoseconds(16), nil, .nanoseconds(10))
]

// --- [TESTS] ---------------------------------------------------------------------------

struct EventUptimeTests {
    @Test(arguments: readings) func aTimestampReadsAsTheUnitNearestNow(
        timestamp: CGEventTimestamp, now: Duration, timebase: (numerator: UInt32, denominator: UInt32)?, uptime: Duration
    ) {
        let timebase = timebase.map { numerator, denominator in mach_timebase_info_data_t(numer: numerator, denom: denominator) }
        #expect(Duration(eventTime: timestamp, readAt: now, timebase: timebase) == uptime)
    }
}
