package import Darwin

// --- [OPERATIONS] ----------------------------------------------------------------------

extension mach_timebase_info_data_t {
    package static var current: Self? {
        var value = Self()
        let status = unsafe mach_timebase_info(&value)
        return status == KERN_SUCCESS ? value.nonzero : nil
    }

    package var nonzero: Self? { numer > 0 && denom > 0 ? self : nil }

    package func duration(forTicks ticks: Int128) -> Duration { Duration(attoseconds: ticks * Int128(numer) * 1_000_000_000 / Int128(denom)) }
}
