internal import CustomDump
internal import Darwin
internal import System
internal import Testing

@testable internal import Processes

// --- [FIXTURES] ------------------------------------------------------------------------

private func ticks(milliseconds: UInt64) -> UInt64 { milliseconds * NSEC_PER_MSEC }

private func reading(
    after interval: Duration = .zero, instance: ProcessInstance = ProcessInstance(pid: 99, started: 1_000), timebase: mach_timebase_info_data_t = .init(numer: 1, denom: 1),
    faults: Int32 = 0, _ change: (inout rusage_info_current) -> Void = { _ in }
) -> ResourceUsage {
    var usage = rusage_info_current()
    change(&usage)
    var task = proc_taskinfo()
    task.pti_faults = faults
    return ResourceUsage(instance: instance, usage: usage, task: task, descriptors: 3, at: SuspendingClock().systemEpoch.advanced(by: interval), timebase: timebase)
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

    @Test func counterDifferencesUseTheWidthAndSignOfTheObservation() throws {
        let before = reading(faults: .max) { usage in
            usage.ri_pageins = .max - 1
            usage.ri_diskio_byteswritten = 10
        }
        let after = reading(after: .seconds(1), faults: .min) { usage in
            usage.ri_pageins = 1
            usage.ri_diskio_byteswritten = 9
        }
        let delta = try ResourceUsage.Interval(from: before, to: after)
        #expect(delta.count(\.usage.ri_pageins) == 3)
        #expect(delta.count(\.usage.ri_diskio_byteswritten) == -1)
        #expect(delta.count(\.task.pti_faults) == 1)
    }

    @Test func signedTicksAreSubtractedBeforeScaling() throws {
        let ratio = mach_timebase_info_data_t(numer: 125, denom: 3)
        let first = reading(timebase: ratio) { $0.ri_user_time = 10 }
        let second = reading(after: .seconds(1), timebase: ratio) { $0.ri_user_time = 7 }
        let other = reading(after: .seconds(1)) { $0.ri_user_time = 7 }
        let interval = try ResourceUsage.Interval(from: first, to: second)
        #expect(interval.measure(\.usage.ri_user_time) == .nanoseconds(-125))
        #expect(other != second)
        #expect(throws: Errno.invalidArgument) { try ResourceUsage.Interval(from: first, to: other) }
    }

    @Test func anIntervalRequiresTheSameLifetimeOrderedReadingsAndANonzeroRatio() throws {
        let first = reading(after: .seconds(1))
        let replacement = reading(after: .seconds(1), instance: .init(pid: 99, started: 1_001))
        #expect(throws: Errno.invalidArgument) { try ResourceUsage.Interval(from: first, to: replacement) }
        #expect(throws: Errno.invalidArgument) { try ResourceUsage.Interval(from: first, to: reading()) }
        [mach_timebase_info_data_t(numer: 1, denom: 0), .init(numer: 0, denom: 1)].forEach { ratio in
            let invalid = reading(timebase: ratio)
            #expect(throws: Errno.invalidArgument) { try ResourceUsage.Interval(from: invalid, to: invalid) }
        }
        let sameInstant = reading(after: .seconds(1)) { $0.ri_user_time = 1 }
        #expect(try ResourceUsage.Interval(from: first, to: sameInstant).cause == .running)
    }
}
