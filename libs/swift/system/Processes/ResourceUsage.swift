public import Darwin
internal import Encoding
internal import Foundation
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct ResourceUsage: Encodable, Equatable, Sendable {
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
        var runnable: Duration { max(measure(\.usage.ri_runnable_time) - cpu, .zero) }

        public var cause: Cause {
            let spent: [(cause: Cause, time: Duration)] = [(.running, cpu), (.runnable, runnable), (.paging, measure(\.usage.ri_page_wait_time_mach))]
            return switch (spent.max { left, right in left.time < right.time }, count(\.usage.ri_diskio_bytesread), count(\.usage.ri_diskio_byteswritten)) {
            case (.some(let longest), _, _) where longest.time > .zero && longest.time * 2 >= duration: longest.cause
            case (_, 0, 0): .idle
            case (_, let read, let written): read >= written ? .reading : .writing
            }
        }

        package func count<Value: FixedWidthInteger>(_ counter: KeyPath<ResourceUsage, Value>) -> Int64 { Int64(truncatingIfNeeded: end[keyPath: counter] &- (start?[keyPath: counter] ?? 0)) }

        package func measure(_ counter: KeyPath<ResourceUsage, UInt64>) -> Duration { Duration(machTicks: count(counter)) }

        public func encode(to encoder: any Encoder) throws(EncodingError) {
            try EncodingError.converting(self, at: encoder.codingPath) {
                var fields = encoder.container(keyedBy: CodingKeys.self)
                try fields.encode(cause, forKey: .cause)
                try fields.encode(duration / .milliseconds(1), forKey: .duration)
                try ResourceUsage.encode(counters: self, into: &fields)
                try fields.encode(end, forKey: .end)
            }
        }
    }

    private enum CodingKeys: CodingKey {
        case cause
        case duration
        case end
        case uptime
        case user
        case system
        case runnable
        case pageWait
        case performanceUser
        case performanceSystem
        case secureSystem
        case performanceSecureSystem
        case billedSystem
        case servicedSystem
        case childUser
        case childSystem
        case childElapsed
        case cpuByQoS
        case diskBytesRead
        case diskBytesWritten
        case logicalBytesWritten
        case pageins
        case pageCacheHits
        case faults
        case copyOnWriteFaults
        case idleWakeups
        case interruptWakeups
        case contextSwitches
        case machSystemCalls
        case unixSystemCalls
        case messagesSent
        case messagesReceived
        case instructions
        case cycles
        case performanceInstructions
        case performanceCycles
        case energy
        case performanceEnergy
        case billedEnergy
        case servicedEnergy
        case childPageins
        case childIdleWakeups
        case childInterruptWakeups
        case executableUUID
        case runsReslide
        case footprint
        case peakFootprint
        case intervalPeakFootprint
        case resident
        case wired
        case virtual
        case neuralFootprint
        case peakNeuralFootprint
        case intervalPeakNeuralFootprint
        case conclaveFootprint
        case threads
        case runningThreads
        case priority
        case descriptors
    }

    private enum QoSClass: CodingKey, CaseIterable {
        case userInteractive
        case userInitiated
        case `default`
        case utility
        case background
        case maintenance
        case legacy

        var counter: KeyPath<ResourceUsage, UInt64> {
            switch self {
            case .userInteractive: \.usage.ri_cpu_time_qos_user_interactive
            case .userInitiated: \.usage.ri_cpu_time_qos_user_initiated
            case .default: \.usage.ri_cpu_time_qos_default
            case .utility: \.usage.ri_cpu_time_qos_utility
            case .background: \.usage.ri_cpu_time_qos_background
            case .maintenance: \.usage.ri_cpu_time_qos_maintenance
            case .legacy: \.usage.ri_cpu_time_qos_legacy
            }
        }
    }

    public let instance: ProcessInstance
    public let usage: rusage_info_current
    public let task: proc_taskinfo
    public let descriptors: Int
    public let at: SuspendingClock.Instant

    package init(instance: ProcessInstance, usage: rusage_info_current, task: proc_taskinfo, descriptors: Int, at: SuspendingClock.Instant) {
        (self.instance, self.usage, self.task, self.descriptors, self.at) = (instance, usage, task, descriptors, at)
    }

    var started: SuspendingClock.Instant { SuspendingClock().systemEpoch.advanced(by: Duration(machTicks: usage.ri_proc_start_abstime)) }
    public var lifetime: Interval { Interval(start: nil, end: self) }

    public static func == (left: Self, right: Self) -> Bool {
        func same<Root, A: Equatable, B: Equatable, C: Equatable, D: Equatable, E: Equatable, F: Equatable>(_ record: (Self) -> Root, _ fields: (Root) -> (A, B, C, D, E, F)) -> Bool {
            fields(record(left)) == fields(record(right))
        }
        return (left.instance, left.descriptors, left.at, UUID(uuid: left.usage.ri_uuid), left.usage.ri_user_time, left.usage.ri_system_time) == (
            right.instance, right.descriptors, right.at, UUID(uuid: right.usage.ri_uuid), right.usage.ri_user_time, right.usage.ri_system_time
        ) && same(\.usage) { usage in (usage.ri_pkg_idle_wkups, usage.ri_interrupt_wkups, usage.ri_pageins, usage.ri_wired_size, usage.ri_resident_size, usage.ri_phys_footprint) }
            && same(\.usage) { usage in
                (usage.ri_proc_start_abstime, usage.ri_proc_exit_abstime, usage.ri_child_user_time, usage.ri_child_system_time, usage.ri_child_pkg_idle_wkups, usage.ri_child_interrupt_wkups)
            }
            && same(\.usage) { usage in
                (usage.ri_child_pageins, usage.ri_child_elapsed_abstime, usage.ri_diskio_bytesread, usage.ri_diskio_byteswritten, usage.ri_cpu_time_qos_default, usage.ri_cpu_time_qos_maintenance)
            }
            && same(\.usage) { usage in
                (
                    usage.ri_cpu_time_qos_background, usage.ri_cpu_time_qos_utility, usage.ri_cpu_time_qos_legacy, usage.ri_cpu_time_qos_user_initiated, usage.ri_cpu_time_qos_user_interactive,
                    usage.ri_billed_system_time
                )
            }
            && same(\.usage) { usage in (usage.ri_serviced_system_time, usage.ri_logical_writes, usage.ri_lifetime_max_phys_footprint, usage.ri_instructions, usage.ri_cycles, usage.ri_billed_energy) }
            && same(\.usage) { usage in (usage.ri_serviced_energy, usage.ri_interval_max_phys_footprint, usage.ri_runnable_time, usage.ri_flags, usage.ri_user_ptime, usage.ri_system_ptime) }
            && same(\.usage) { usage in (usage.ri_pinstructions, usage.ri_pcycles, usage.ri_energy_nj, usage.ri_penergy_nj, usage.ri_secure_time_in_system, usage.ri_secure_ptime_in_system) }
            && same(\.usage) { usage in
                (
                    usage.ri_neural_footprint, usage.ri_lifetime_max_neural_footprint, usage.ri_interval_max_neural_footprint, usage.ri_conclave_footprint, usage.ri_page_wait_time_mach,
                    usage.ri_page_cache_hits
                )
            } && same(\.task) { task in (task.pti_virtual_size, task.pti_resident_size, task.pti_total_user, task.pti_total_system, task.pti_threads_user, task.pti_threads_system) }
            && same(\.task) { task in (task.pti_policy, task.pti_faults, task.pti_pageins, task.pti_cow_faults, task.pti_messages_sent, task.pti_messages_received) }
            && same(\.task) { task in (task.pti_syscalls_mach, task.pti_syscalls_unix, task.pti_csw, task.pti_threadnum, task.pti_numrunning, task.pti_priority) }
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            let sizes: KeyValuePairs<CodingKeys, KeyPath<Self, UInt64>> = [
                .footprint: \.usage.ri_phys_footprint, .peakFootprint: \.usage.ri_lifetime_max_phys_footprint, .intervalPeakFootprint: \.usage.ri_interval_max_phys_footprint,
                .resident: \.usage.ri_resident_size, .wired: \.usage.ri_wired_size, .virtual: \.task.pti_virtual_size, .neuralFootprint: \.usage.ri_neural_footprint,
                .peakNeuralFootprint: \.usage.ri_lifetime_max_neural_footprint, .intervalPeakNeuralFootprint: \.usage.ri_interval_max_neural_footprint,
                .conclaveFootprint: \.usage.ri_conclave_footprint
            ]
            try Self.encode(counters: lifetime, into: &fields)
            try sizes.forEach { key, size in try fields.encode(self[keyPath: size], forKey: key) }
            try fields.encode(lifetime.duration / .milliseconds(1), forKey: .uptime)
            try fields.encode(UUID(uuid: usage.ri_uuid), forKey: .executableUUID)
            try fields.encode(usage.ri_flags & UInt64(RU_PROC_RUNS_RESLIDE) != 0, forKey: .runsReslide)
            try fields.encode(task.pti_threadnum, forKey: .threads)
            try fields.encode(task.pti_numrunning, forKey: .runningThreads)
            try fields.encode(task.pti_priority, forKey: .priority)
            try fields.encode(descriptors, forKey: .descriptors)
        }
    }

    private static func encode(counters spent: Interval, into fields: inout KeyedEncodingContainer<CodingKeys>) throws(EncodingError) {
        try EncodingError.converting(spent, at: fields.codingPath) {
            let times: KeyValuePairs<CodingKeys, KeyPath<Self, UInt64>> = [
                .user: \.usage.ri_user_time, .system: \.usage.ri_system_time, .pageWait: \.usage.ri_page_wait_time_mach, .performanceUser: \.usage.ri_user_ptime,
                .performanceSystem: \.usage.ri_system_ptime, .secureSystem: \.usage.ri_secure_time_in_system, .performanceSecureSystem: \.usage.ri_secure_ptime_in_system,
                .billedSystem: \.usage.ri_billed_system_time, .servicedSystem: \.usage.ri_serviced_system_time, .childUser: \.usage.ri_child_user_time, .childSystem: \.usage.ri_child_system_time,
                .childElapsed: \.usage.ri_child_elapsed_abstime
            ]
            let counts: KeyValuePairs<CodingKeys, KeyPath<Self, UInt64>> = [
                .diskBytesRead: \.usage.ri_diskio_bytesread, .diskBytesWritten: \.usage.ri_diskio_byteswritten, .logicalBytesWritten: \.usage.ri_logical_writes, .pageins: \.usage.ri_pageins,
                .pageCacheHits: \.usage.ri_page_cache_hits, .idleWakeups: \.usage.ri_pkg_idle_wkups, .interruptWakeups: \.usage.ri_interrupt_wkups, .instructions: \.usage.ri_instructions,
                .cycles: \.usage.ri_cycles, .performanceInstructions: \.usage.ri_pinstructions, .performanceCycles: \.usage.ri_pcycles, .energy: \.usage.ri_energy_nj,
                .performanceEnergy: \.usage.ri_penergy_nj, .billedEnergy: \.usage.ri_billed_energy, .servicedEnergy: \.usage.ri_serviced_energy, .childPageins: \.usage.ri_child_pageins,
                .childIdleWakeups: \.usage.ri_child_pkg_idle_wkups, .childInterruptWakeups: \.usage.ri_child_interrupt_wkups
            ]
            let events: KeyValuePairs<CodingKeys, KeyPath<Self, Int32>> = [
                .faults: \.task.pti_faults, .copyOnWriteFaults: \.task.pti_cow_faults, .contextSwitches: \.task.pti_csw, .machSystemCalls: \.task.pti_syscalls_mach,
                .unixSystemCalls: \.task.pti_syscalls_unix, .messagesSent: \.task.pti_messages_sent, .messagesReceived: \.task.pti_messages_received
            ]
            try fields.encode(spent.runnable / .milliseconds(1), forKey: .runnable)
            try times.forEach { key, counter in try fields.encode(spent.measure(counter) / .milliseconds(1), forKey: key) }
            try counts.forEach { key, counter in try fields.encode(spent.count(counter), forKey: key) }
            try events.forEach { key, counter in try fields.encode(spent.count(counter), forKey: key) }
            var cpuByQoS = fields.nestedContainer(keyedBy: QoSClass.self, forKey: .cpuByQoS)
            try QoSClass.allCases.forEach { qos in try cpuByQoS.encode(spent.measure(qos.counter) / .milliseconds(1), forKey: qos) }
        }
    }
}

extension ResourceUsage {
    public init(of instance: ProcessInstance) throws(Errno) {
        self = try instance.read { () throws(Errno) -> Self in
            let task = try information(of: instance.pid, PROC_PIDTASKALLINFO, as: proc_taskallinfo.self)
            let identity: Result<Void, Errno> = ProcessInstance(task.pbsd) == instance ? .success(()) : .failure(.noSuchProcess)
            try identity.get()
            let descriptors = try fileDescriptors(of: instance.pid).count
            var usage = rusage_info_current()
            let status = withUnsafeMutablePointer(to: &usage) { usage in
                unsafe usage.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { buffer in unsafe proc_pid_rusage(instance.pid, RUSAGE_INFO_CURRENT, buffer) }
            }
            return switch status {
            case 0: Self(instance: instance, usage: usage, task: task.ptinfo, descriptors: descriptors, at: .now)
            default: throw Errno(rawValue: errno)
            }
        }
    }
}

extension ResourceUsage.Interval {
    public init(since start: ResourceUsage) throws(Errno) { try self.init(from: start, to: ResourceUsage(of: start.instance)) }

    public init(from start: ResourceUsage, to end: ResourceUsage) throws(Errno) {
        let valid: Result<Void, Errno> = start.instance == end.instance && start.at <= end.at ? .success(()) : .failure(.invalidArgument)
        try valid.get()
        self.init(start: start, end: end)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Duration {
    private static let timebase: mach_timebase_info_data_t = {
        var timebase = mach_timebase_info_data_t()
        let status = unsafe mach_timebase_info(&timebase)
        precondition(status == KERN_SUCCESS)
        return timebase
    }()

    fileprivate init(machTicks ticks: some BinaryInteger) { self = .nanoseconds(ticks) * Self.timebase.numer / Self.timebase.denom }
}
