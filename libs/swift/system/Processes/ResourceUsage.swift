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
        public var userTime: Duration { measure(\.usage.ri_user_time) }
        public var systemTime: Duration { measure(\.usage.ri_system_time) }
        public var cpu: Duration { userTime + systemTime }
        public var runnable: Duration { runnable(excluding: cpu) }
        public var pageWait: Duration { measure(\.usage.ri_page_wait_time_mach) }
        public var diskBytes: (read: Int64, written: Int64) { (count(\.usage.ri_diskio_bytesread), count(\.usage.ri_diskio_byteswritten)) }
        public var cause: Cause { cause { spent, interval in spent * 2 >= interval } }

        public func cause(when dominates: (_ spent: Duration, _ interval: Duration) -> Bool) -> Cause {
            let running = cpu
            let waiting = runnable(excluding: running)
            switch max(running, waiting, pageWait) {
            case let longest where longest <= .zero || !dominates(longest, duration):
                let (read, written) = diskBytes
                return max(read, written) <= 0 ? .idle : read >= written ? .reading : .writing
            case running: return .running
            case waiting: return .runnable
            default: return .paging
            }
        }

        private func runnable(excluding running: Duration) -> Duration { max(measure(\.usage.ri_runnable_time) - running, .zero) }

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
        func identical<Record: BitwiseCopyable>(_ lhs: Record, _ rhs: Record) -> Bool {
            withUnsafeBytes(of: lhs) { first in withUnsafeBytes(of: rhs) { second in unsafe first.elementsEqual(second) } }
        }
        return (left.instance, left.descriptors, left.at) == (right.instance, right.descriptors, right.at) && (left.timebase.numer, left.timebase.denom) == (right.timebase.numer, right.timebase.denom)
            && identical(left.usage, right.usage) && identical(left.task, right.task)
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        let elapsed = lifetime
        try Self.encode(counters: elapsed, into: &fields)
        try Self.encode(
            (.footprint, usage.ri_phys_footprint), (.peakFootprint, usage.ri_lifetime_max_phys_footprint), (.intervalPeakFootprint, usage.ri_interval_max_phys_footprint),
            (.resident, usage.ri_resident_size), (.wired, usage.ri_wired_size), (.virtual, task.pti_virtual_size), (.neuralFootprint, usage.ri_neural_footprint),
            (.peakNeuralFootprint, usage.ri_lifetime_max_neural_footprint), (.intervalPeakNeuralFootprint, usage.ri_interval_max_neural_footprint), (.conclaveFootprint, usage.ri_conclave_footprint),
            (.uptime, elapsed.duration / .milliseconds(1)), (.executableUUID, UUID(uuid: usage.ri_uuid)), (.runsReslide, usage.ri_flags & UInt64(RU_PROC_RUNS_RESLIDE) != 0),
            (.threads, task.pti_threadnum), (.runningThreads, task.pti_numrunning), (.priority, task.pti_priority), (.descriptors, descriptors), into: &fields)
    }

    private static func encode(counters spent: borrowing Interval, into fields: inout KeyedEncodingContainer<CodingKeys>) throws(any Error) {
        func milliseconds(_ counter: KeyPath<ResourceUsage, UInt64>) -> Double { spent.measure(counter) / .milliseconds(1) }
        let bytes = spent.diskBytes
        try encode(
            (.runnable, spent.runnable / .milliseconds(1)), (.user, spent.userTime / .milliseconds(1)), (.system, spent.systemTime / .milliseconds(1)), (.pageWait, spent.pageWait / .milliseconds(1)),
            (.performanceUser, milliseconds(\.usage.ri_user_ptime)), (.performanceSystem, milliseconds(\.usage.ri_system_ptime)), (.secureSystem, milliseconds(\.usage.ri_secure_time_in_system)),
            (.performanceSecureSystem, milliseconds(\.usage.ri_secure_ptime_in_system)), (.billedSystem, milliseconds(\.usage.ri_billed_system_time)),
            (.servicedSystem, milliseconds(\.usage.ri_serviced_system_time)), (.childUser, milliseconds(\.usage.ri_child_user_time)), (.childSystem, milliseconds(\.usage.ri_child_system_time)),
            (.childElapsed, milliseconds(\.usage.ri_child_elapsed_abstime)), into: &fields)
        try encode(
            (.diskBytesRead, bytes.read), (.diskBytesWritten, bytes.written), (.logicalBytesWritten, spent.count(\.usage.ri_logical_writes)), (.pageins, spent.count(\.usage.ri_pageins)),
            (.pageCacheHits, spent.count(\.usage.ri_page_cache_hits)), (.idleWakeups, spent.count(\.usage.ri_pkg_idle_wkups)), (.interruptWakeups, spent.count(\.usage.ri_interrupt_wkups)),
            (.instructions, spent.count(\.usage.ri_instructions)), (.cycles, spent.count(\.usage.ri_cycles)), (.performanceInstructions, spent.count(\.usage.ri_pinstructions)),
            (.performanceCycles, spent.count(\.usage.ri_pcycles)), (.energy, spent.count(\.usage.ri_energy_nj)), (.performanceEnergy, spent.count(\.usage.ri_penergy_nj)),
            (.billedEnergy, spent.count(\.usage.ri_billed_energy)), (.servicedEnergy, spent.count(\.usage.ri_serviced_energy)), (.childPageins, spent.count(\.usage.ri_child_pageins)),
            (.childIdleWakeups, spent.count(\.usage.ri_child_pkg_idle_wkups)), (.childInterruptWakeups, spent.count(\.usage.ri_child_interrupt_wkups)), into: &fields)
        try encode(
            (.faults, spent.count(\.task.pti_faults)), (.copyOnWriteFaults, spent.count(\.task.pti_cow_faults)), (.contextSwitches, spent.count(\.task.pti_csw)),
            (.machSystemCalls, spent.count(\.task.pti_syscalls_mach)), (.unixSystemCalls, spent.count(\.task.pti_syscalls_unix)), (.messagesSent, spent.count(\.task.pti_messages_sent)),
            (.messagesReceived, spent.count(\.task.pti_messages_received)), into: &fields)
        var cpuByQoS = fields.nestedContainer(keyedBy: CodingKeys.self, forKey: .cpuByQoS)
        try encode(
            (.userInteractive, milliseconds(\.usage.ri_cpu_time_qos_user_interactive)), (.userInitiated, milliseconds(\.usage.ri_cpu_time_qos_user_initiated)),
            (.default, milliseconds(\.usage.ri_cpu_time_qos_default)), (.utility, milliseconds(\.usage.ri_cpu_time_qos_utility)), (.background, milliseconds(\.usage.ri_cpu_time_qos_background)),
            (.maintenance, milliseconds(\.usage.ri_cpu_time_qos_maintenance)), (.legacy, milliseconds(\.usage.ri_cpu_time_qos_legacy)), into: &cpuByQoS)
    }

    private static func encode<each Value: Encodable>(_ values: repeat (CodingKeys, each Value), into fields: inout KeyedEncodingContainer<CodingKeys>) throws(any Error) {
        repeat try fields.encode((each values).1, forKey: (each values).0)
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
