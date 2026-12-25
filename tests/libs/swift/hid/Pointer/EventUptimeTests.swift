internal import CoreGraphics
internal import Darwin
internal import Testing

@testable internal import Pointer

// --- [TESTS] ---------------------------------------------------------------------------

struct EventUptimeTests {
    @Test(arguments: [
        (CGEventTimestamp(1_000_000_000_000), Duration.seconds(1_000)), (24_000_000_000, .seconds(1_000)), (24_006_000_000, .milliseconds(1_000_250)), (999_750_000_000, .milliseconds(999_750)),
        (.max, .nanoseconds(UInt64.max))
    ]) func readsTicksOfTheHardwareAndNanosecondsOfAProcessAsOneTime(timestamp: CGEventTimestamp, uptime: Duration) {
        var timebase = mach_timebase_info_data_t()
        (timebase.numer, timebase.denom) = (125, 3)
        #expect(Duration(eventTime: timestamp, readAt: .seconds(1_000), timebase: timebase) == uptime)
    }
}
