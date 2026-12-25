public import CoreGraphics
internal import Darwin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGEvent {
    public func uptime(readAt now: Duration = SuspendingClock().systemEpoch.duration(to: .now)) -> Duration { Duration(eventTime: timestamp, readAt: now, timebase: .system) }
}

extension Duration {
    init(eventTime: CGEventTimestamp, readAt now: Self, timebase: mach_timebase_info_data_t) {
        let nanoseconds = Self.nanoseconds(eventTime)
        let ticks = nanoseconds * timebase.numer / timebase.denom
        let distance = { (reading: Self) in max(reading, now) - min(reading, now) }
        self = distance(ticks) < distance(nanoseconds) ? ticks : nanoseconds
    }
}

extension mach_timebase_info_data_t {
    fileprivate static let system = {
        var timebase = Self()
        let status = unsafe mach_timebase_info(&timebase)
        precondition(status == KERN_SUCCESS)
        return timebase
    }()
}
