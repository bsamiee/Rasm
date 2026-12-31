internal import Concurrency
public import CoreGraphics
internal import Darwin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGEvent { public func uptime(readAt now: Duration = SuspendingClock().systemEpoch.duration(to: .now)) -> Duration { Duration(eventTime: timestamp, readAt: now) } }

extension Duration {
    init(eventTime: CGEventTimestamp, readAt now: Self, timebase: mach_timebase_info_data_t? = mach_timebase_info_data_t.current) {
        let nanoseconds = Self.nanoseconds(eventTime)
        let ticks = timebase?.nonzero?.duration(forTicks: Int128(eventTime)) ?? nanoseconds
        let distance = { (reading: Self) in max(reading, now) - min(reading, now) }
        self = distance(ticks) < distance(nanoseconds) ? ticks : nanoseconds
    }
}
