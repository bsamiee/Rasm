internal import CoreMetrics
internal import CustomDump
internal import Darwin
internal import InMemoryLogging
internal import Logging
internal import MetricsTestKit
internal import Processes
internal import ServiceLifecycle
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [FIXTURES] ------------------------------------------------------------------------

private func usage(_ spent: UInt64, after elapsed: Duration) -> ResourceUsage {
    var usage = rusage_info_current()
    usage.ri_user_time = spent * NSEC_PER_SEC
    var task = proc_taskinfo()
    task.pti_faults = Int32(spent)
    return ResourceUsage(
        instance: ProcessInstance(pid: 77, started: 1), usage: usage, task: task, descriptors: 4, at: SuspendingClock().systemEpoch.advanced(by: elapsed),
        timebase: mach_timebase_info_data_t(numer: 1, denom: 1))
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ProcessUsageTests {
    @Test func countsOnlyWhatACounterGainedAndReadsOnceMoreAtShutdown() async throws {
        let (metrics, store) = (TestMetrics(), InMemoryLogHandler())
        let logger = Logger(label: "usage") { _ in store }
        let samples = Mutex([usage(10, after: .seconds(100)), usage(8, after: .seconds(100)), usage(12, after: .seconds(101))][...])
        let (ticks, tick) = AsyncStream<Void>.makeStream()
        let (reads, read) = AsyncStream<Void>.makeStream()
        let service = Telemetry.processUsage(
            every: .seconds(1), detail: .detailed, reporting: logger, ticks: { _ in ticks },
            read: { previous in
                defer { read.yield() }
                switch (previous, samples.withLock { held in held.popFirst() }) {
                case (_, nil): throw Refusal("read")
                case (nil, let sample?): return sample.lifetime
                case (let previous?, let sample?): return try ResourceUsage.Interval(from: previous, to: sample)
                }
            }, processors: 2)
        let group = ServiceGroup(services: [service], logger: logger)
        tick.yield()
        try await withMetricsFactory(metrics) {
            let running = Task { try await group.run() }
            _ = await reads.prefix(2).reduce(0) { count, _ in count + 1 }
            await group.triggerGracefulShutdown()
            try await running.value
        }
        expectNoDifference(metrics.counters(label: "process.paging.faults").map(\.values), [[10, 0, 2]])
        expectNoDifference(metrics.recorders(label: "process.cpu.utilization", dimensions: [("cpu.mode", "user"), ("unit", "1")]).map(\.values), [[0.05, 1]])
        expectNoDifference(store.entries, [])
    }
}
