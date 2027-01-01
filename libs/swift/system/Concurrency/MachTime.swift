public import Darwin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension mach_timebase_info_data_t {
    public static var current: Self? {
        var value = Self()
        let status = unsafe mach_timebase_info(&value)
        return status == KERN_SUCCESS ? value.nonzero : nil
    }

    public var nonzero: Self? { numer > 0 && denom > 0 ? self : nil }

    public func duration(from start: UInt64 = 0, to end: UInt64) -> Duration? { nonzero?.duration(forTicks: Int128(end) - Int128(start)) }

    package func duration(forTicks ticks: Int128) -> Duration { .nanoseconds(numer) * ticks / denom }
}
