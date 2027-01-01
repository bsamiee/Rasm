internal import Concurrency
public import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import MemberwiseInit
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.package) public struct ResourceUsage: Encodable, Equatable, Sendable {
    public struct Interval: Encodable, Equatable, Sendable {
        public enum Cause: String, Encodable, Sendable {
            case running
            case runnable
            case paging
            case reading
            case writing
            case idle
        }

        public let start: ResourceUsage?
        public let end: ResourceUsage

        public var duration: Duration { (start?.at ?? end.started).duration(to: end.at) }
        public var cpu: Duration { measure(\.usage.ri_user_time) + measure(\.usage.ri_system_time) }
        public var cause: Cause { cause { spent, interval in spent * 2 >= interval } }

        public func cause(when dominates: (_ spent: Duration, _ interval: Duration) -> Bool) -> Cause {
            let running = cpu
            let waiting = runnable(excluding: running)
            let longest = max(running, waiting, measure(\.usage.ri_page_wait_time_mach))
            let timed = longest > .zero && dominates(longest, duration) ? longest : nil
            return switch (timed, count(\.usage.ri_diskio_bytesread), count(\.usage.ri_diskio_byteswritten)) {
            case (running?, _, _): .running
            case (waiting?, _, _): .runnable
            case (.some, _, _): .paging
            case (nil, 0, 0): .idle
            case (nil, let read, let written): read >= written ? .reading : .writing
            }
        }

        fileprivate func runnable(excluding running: Duration) -> Duration { max(measure(\.usage.ri_runnable_time) - running, .zero) }

        public func count<Value: FixedWidthInteger>(_ counter: KeyPath<ResourceUsage, Value>) -> Int64 { Int64(truncatingIfNeeded: end[keyPath: counter] &- (start?[keyPath: counter] ?? 0)) }
        public func measure(_ counter: KeyPath<ResourceUsage, UInt64>) -> Duration { end.timebase.duration(forTicks: Int128(count(counter))) }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(cause, forKey: .cause)
            try fields.encode(duration / .milliseconds(1), forKey: .duration)
            try ResourceUsage.encode(counters: self, into: &fields)
            try fields.encode(end, forKey: .end)
        }
    }

    private enum CodingKeys: CodingKey {
        case cause, duration, end, uptime
        case user, system, runnable, pageWait, performanceUser, performanceSystem, secureSystem, performanceSecureSystem, billedSystem, servicedSystem
        case childUser, childSystem, childElapsed, childPageins, childIdleWakeups, childInterruptWakeups
        case cpuByQoS, userInteractive, userInitiated, `default`, utility, background, maintenance, legacy
        case diskBytesRead, diskBytesWritten, logicalBytesWritten, pageins, pageCacheHits, faults, copyOnWriteFaults
        case idleWakeups, interruptWakeups, contextSwitches, machSystemCalls, unixSystemCalls, messagesSent, messagesReceived
        case instructions, cycles, performanceInstructions, performanceCycles, energy, performanceEnergy, billedEnergy, servicedEnergy
        case executableUUID, runsReslide, footprint, peakFootprint, intervalPeakFootprint, resident, wired, virtual
        case neuralFootprint, peakNeuralFootprint, intervalPeakNeuralFootprint, conclaveFootprint
        case threads, runningThreads, priority, descriptors

        static let sizes: [(Self, any KeyPath<ResourceUsage, UInt64> & Sendable)] = [
            (.footprint, \.usage.ri_phys_footprint), (.peakFootprint, \.usage.ri_lifetime_max_phys_footprint), (.intervalPeakFootprint, \.usage.ri_interval_max_phys_footprint),
            (.resident, \.usage.ri_resident_size), (.wired, \.usage.ri_wired_size), (.virtual, \.task.pti_virtual_size), (.neuralFootprint, \.usage.ri_neural_footprint),
            (.peakNeuralFootprint, \.usage.ri_lifetime_max_neural_footprint), (.intervalPeakNeuralFootprint, \.usage.ri_interval_max_neural_footprint),
            (.conclaveFootprint, \.usage.ri_conclave_footprint)
        ]
        static let times: [(Self, any KeyPath<ResourceUsage, UInt64> & Sendable)] = [
            (.user, \.usage.ri_user_time), (.system, \.usage.ri_system_time), (.pageWait, \.usage.ri_page_wait_time_mach), (.performanceUser, \.usage.ri_user_ptime),
            (.performanceSystem, \.usage.ri_system_ptime), (.secureSystem, \.usage.ri_secure_time_in_system), (.performanceSecureSystem, \.usage.ri_secure_ptime_in_system),
            (.billedSystem, \.usage.ri_billed_system_time), (.servicedSystem, \.usage.ri_serviced_system_time), (.childUser, \.usage.ri_child_user_time), (.childSystem, \.usage.ri_child_system_time),
            (.childElapsed, \.usage.ri_child_elapsed_abstime)
        ]
        static let counts: [(Self, any KeyPath<ResourceUsage, UInt64> & Sendable)] = [
            (.diskBytesRead, \.usage.ri_diskio_bytesread), (.diskBytesWritten, \.usage.ri_diskio_byteswritten), (.logicalBytesWritten, \.usage.ri_logical_writes), (.pageins, \.usage.ri_pageins),
            (.pageCacheHits, \.usage.ri_page_cache_hits), (.idleWakeups, \.usage.ri_pkg_idle_wkups), (.interruptWakeups, \.usage.ri_interrupt_wkups), (.instructions, \.usage.ri_instructions),
            (.cycles, \.usage.ri_cycles), (.performanceInstructions, \.usage.ri_pinstructions), (.performanceCycles, \.usage.ri_pcycles), (.energy, \.usage.ri_energy_nj),
            (.performanceEnergy, \.usage.ri_penergy_nj), (.billedEnergy, \.usage.ri_billed_energy), (.servicedEnergy, \.usage.ri_serviced_energy), (.childPageins, \.usage.ri_child_pageins),
            (.childIdleWakeups, \.usage.ri_child_pkg_idle_wkups), (.childInterruptWakeups, \.usage.ri_child_interrupt_wkups)
        ]
        static let events: [(Self, any KeyPath<ResourceUsage, Int32> & Sendable)] = [
            (.faults, \.task.pti_faults), (.copyOnWriteFaults, \.task.pti_cow_faults), (.contextSwitches, \.task.pti_csw), (.machSystemCalls, \.task.pti_syscalls_mach),
            (.unixSystemCalls, \.task.pti_syscalls_unix), (.messagesSent, \.task.pti_messages_sent), (.messagesReceived, \.task.pti_messages_received)
        ]
        static let quality: [(Self, any KeyPath<ResourceUsage, UInt64> & Sendable)] = [
            (.userInteractive, \.usage.ri_cpu_time_qos_user_interactive), (.userInitiated, \.usage.ri_cpu_time_qos_user_initiated), (.default, \.usage.ri_cpu_time_qos_default),
            (.utility, \.usage.ri_cpu_time_qos_utility), (.background, \.usage.ri_cpu_time_qos_background), (.maintenance, \.usage.ri_cpu_time_qos_maintenance),
            (.legacy, \.usage.ri_cpu_time_qos_legacy)
        ]
    }

    public let instance: ProcessInstance
    public let usage: rusage_info_current
    public let task: proc_taskinfo
    public let descriptors: Int
    public let at: SuspendingClock.Instant
    package let timebase: mach_timebase_info_data_t

    public var lifetime: Interval { Interval(start: nil, end: self) }
    var started: SuspendingClock.Instant { SuspendingClock().systemEpoch.advanced(by: timebase.duration(forTicks: Int128(usage.ri_proc_start_abstime))) }

    public static func == (left: Self, right: Self) -> Bool {
        (left.instance, left.descriptors, left.at) == (right.instance, right.descriptors, right.at) && (left.timebase.numer, left.timebase.denom) == (right.timebase.numer, right.timebase.denom)
            && withUnsafeBytes(of: (left.usage, left.task)) { left in withUnsafeBytes(of: (right.usage, right.task)) { right in unsafe left.elementsEqual(right) } }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try Self.encode(counters: lifetime, into: &fields)
        try CodingKeys.sizes.forEach { key, size in try fields.encode(self[keyPath: size], forKey: key) }
        try fields.encode(lifetime.duration / .milliseconds(1), forKey: .uptime)
        try fields.encode(UUID(uuid: usage.ri_uuid), forKey: .executableUUID)
        try fields.encode(usage.ri_flags & UInt64(RU_PROC_RUNS_RESLIDE) != 0, forKey: .runsReslide)
        try fields.encode(task.pti_threadnum, forKey: .threads)
        try fields.encode(task.pti_numrunning, forKey: .runningThreads)
        try fields.encode(task.pti_priority, forKey: .priority)
        try fields.encode(descriptors, forKey: .descriptors)
    }

    private static func encode(counters spent: Interval, into fields: inout KeyedEncodingContainer<CodingKeys>) throws(any Error) {
        try fields.encode(spent.runnable(excluding: spent.cpu) / .milliseconds(1), forKey: .runnable)
        try CodingKeys.times.forEach { key, counter in try fields.encode(spent.measure(counter) / .milliseconds(1), forKey: key) }
        try CodingKeys.counts.forEach { key, counter in try fields.encode(spent.count(counter), forKey: key) }
        try CodingKeys.events.forEach { key, counter in try fields.encode(spent.count(counter), forKey: key) }
        var cpuByQoS = fields.nestedContainer(keyedBy: CodingKeys.self, forKey: .cpuByQoS)
        try CodingKeys.quality.forEach { key, counter in try cpuByQoS.encode(spent.measure(counter) / .milliseconds(1), forKey: key) }
    }
}

extension ResourceUsage {
    public init(of instance: ProcessInstance) throws(Errno) {
        self = try instance.sample { () throws(Errno) in
            let timebase = try Errno.require(mach_timebase_info_data_t.current, or: .ioError)
            var usage = rusage_info_current()
            _ = try fileCall(retryingInterrupts: true) {
                withUnsafeMutablePointer(to: &usage) { usage in
                    unsafe usage.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { buffer in unsafe proc_pid_rusage(instance.pid, RUSAGE_INFO_CURRENT, buffer) }
                }
            }
            let descriptors = try fileDescriptors(of: instance.pid).count
            let counted = try information(of: instance.pid, PROC_PIDTASKALLINFO, as: proc_taskallinfo.self)
            return (Self(instance: instance, usage: usage, task: counted.ptinfo, descriptors: descriptors, at: .now, timebase: timebase), counted.pbsd)
        }
    }
}

extension ResourceUsage.Interval {
    public init(since start: ResourceUsage) throws(Errno) { try self.init(from: start, to: ResourceUsage(of: start.instance)) }

    public init(from start: ResourceUsage, to end: ResourceUsage) throws(Errno) {
        let ratio = try Errno.require(start.timebase.nonzero, or: .invalidArgument)
        try Errno.require(start.instance == end.instance && start.at <= end.at && (ratio.numer, ratio.denom) == (end.timebase.numer, end.timebase.denom), .invalidArgument)
        self.init(start: start, end: end)
    }
}
