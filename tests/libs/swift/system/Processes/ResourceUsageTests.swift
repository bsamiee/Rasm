internal import CustomDump
internal import Darwin
internal import Testing

@testable internal import Processes

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ResourceUsageTests {
    private static func makeTimebaseTicks(for duration: Duration) -> UInt64 {
        var info = mach_timebase_info_data_t()
        _ = unsafe mach_timebase_info(&info)
        let nanos = UInt64(duration.components.seconds) * 1_000_000_000 + UInt64(duration.components.attoseconds / 1_000_000_000)
        return nanos * UInt64(info.denom) / UInt64(info.numer)
    }

    @Test
    func comparesMeaningfulKernelFieldsRatherThanReservedBytes() {
        let instance = ProcessInstance(pid: 99, started: 1_000)
        let instant = SuspendingClock().systemEpoch
        let baseline = ResourceUsage(instance: instance, usage: rusage_info_current(), task: proc_taskinfo(), descriptors: 3, at: instant)

        var usage = rusage_info_current()
        usage.ri_reserved.0 = 1
        #expect(baseline == ResourceUsage(instance: instance, usage: usage, task: proc_taskinfo(), descriptors: 3, at: instant))

        usage.ri_page_cache_hits = 1
        #expect(baseline != ResourceUsage(instance: instance, usage: usage, task: proc_taskinfo(), descriptors: 3, at: instant))

        var task = proc_taskinfo()
        task.pti_policy = 1
        #expect(baseline != ResourceUsage(instance: instance, usage: rusage_info_current(), task: task, descriptors: 3, at: instant))
    }

    @Test
    func classifiesIntervalCausesDeterministicallyFromCounters() {
        let instance = ProcessInstance(pid: 99, started: 1_000)
        let t0 = SuspendingClock().systemEpoch
        let t1 = t0.advanced(by: .seconds(1))

        let start = ResourceUsage(
            instance: instance,
            usage: rusage_info_current(),
            task: proc_taskinfo(),
            descriptors: 3,
            at: t0,
        )

        var cpuUsage = rusage_info_current()
        cpuUsage.ri_user_time = Self.makeTimebaseTicks(for: .milliseconds(700))
        let cpuInterval = ResourceUsage.Interval(
            start: start,
            end: ResourceUsage(instance: instance, usage: cpuUsage, task: proc_taskinfo(), descriptors: 3, at: t1),
        )
        expectNoDifference(cpuInterval.cause, .running)

        var idleUsage = rusage_info_current()
        idleUsage.ri_user_time = Self.makeTimebaseTicks(for: .milliseconds(10))
        let idleInterval = ResourceUsage.Interval(
            start: start,
            end: ResourceUsage(instance: instance, usage: idleUsage, task: proc_taskinfo(), descriptors: 3, at: t1),
        )
        expectNoDifference(idleInterval.cause, .idle)

        var readUsage = rusage_info_current()
        readUsage.ri_diskio_bytesread = 4_096
        readUsage.ri_diskio_byteswritten = 512
        let readInterval = ResourceUsage.Interval(
            start: start,
            end: ResourceUsage(instance: instance, usage: readUsage, task: proc_taskinfo(), descriptors: 3, at: t1),
        )
        expectNoDifference(readInterval.cause, .reading)

        var writeUsage = rusage_info_current()
        writeUsage.ri_diskio_bytesread = 512
        writeUsage.ri_diskio_byteswritten = 4_096
        let writeInterval = ResourceUsage.Interval(
            start: start,
            end: ResourceUsage(instance: instance, usage: writeUsage, task: proc_taskinfo(), descriptors: 3, at: t1),
        )
        expectNoDifference(writeInterval.cause, .writing)
    }
}
