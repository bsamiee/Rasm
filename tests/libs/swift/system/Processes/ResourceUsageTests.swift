internal import CustomDump
internal import Darwin
internal import Testing

@testable internal import Processes

// --- [FIXTURES] ------------------------------------------------------------------------

private func ticks(milliseconds: UInt64) -> UInt64 {
    var timebase = mach_timebase_info_data_t()
    _ = unsafe mach_timebase_info(&timebase)
    return milliseconds * NSEC_PER_MSEC * UInt64(timebase.denom) / UInt64(timebase.numer)
}

private func reading(after interval: Duration = .zero, _ change: (inout rusage_info_current) -> Void = { _ in }) -> ResourceUsage {
    var usage = rusage_info_current()
    change(&usage)
    return ResourceUsage(instance: ProcessInstance(pid: 99, started: 1_000), usage: usage, task: proc_taskinfo(), descriptors: 3, at: SuspendingClock().systemEpoch.advanced(by: interval))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ResourceUsageTests {
    @Test func aChangeOfAnyByteOfTheKernelRecordIsUnequal() {
        let equal = (0..<MemoryLayout<rusage_info_current>.size).filter { offset in reading() == reading { usage in withUnsafeMutableBytes(of: &usage) { bytes in unsafe bytes[offset] = 1 } } }
        expectNoDifference(equal, [])
        expectNoDifference(reading(), reading())
    }

    private static let spending: [(ResourceUsage.Interval.Cause, @Sendable (inout rusage_info_current) -> Void)] = [
        (.idle, { usage in usage.ri_user_time = ticks(milliseconds: 499) }), (.running, { usage in usage.ri_user_time = ticks(milliseconds: 500) }),
        (.running, { usage in (usage.ri_user_time, usage.ri_system_time) = (ticks(milliseconds: 250), ticks(milliseconds: 250)) }),
        (.idle, { usage in (usage.ri_user_time, usage.ri_runnable_time) = (ticks(milliseconds: 1), ticks(milliseconds: 500)) }),
        (.runnable, { usage in (usage.ri_user_time, usage.ri_runnable_time) = (ticks(milliseconds: 1), ticks(milliseconds: 501)) }),
        (.idle, { usage in usage.ri_page_wait_time_mach = ticks(milliseconds: 499) }), (.paging, { usage in usage.ri_page_wait_time_mach = ticks(milliseconds: 500) }),
        (.reading, { usage in (usage.ri_diskio_bytesread, usage.ri_diskio_byteswritten) = (1, 1) }), (.writing, { usage in (usage.ri_diskio_bytesread, usage.ri_diskio_byteswritten) = (1, 2) })
    ]

    @Test(arguments: spending) func namesWhatHeldHalfOfTheIntervalAheadOfTheLargerTransfer(cause: ResourceUsage.Interval.Cause, spent: @Sendable (inout rusage_info_current) -> Void) throws {
        expectNoDifference(try ResourceUsage.Interval(from: reading(), to: reading(after: .seconds(1), spent)).cause, cause)
    }
}
