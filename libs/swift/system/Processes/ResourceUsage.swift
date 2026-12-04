package import Darwin
import Encoding
import Foundation
import IOKit.pwr_mgt
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct ResourceUsage: Encodable, Equatable, Sendable {
    package struct Interval: Encodable, Equatable, Sendable {
        package enum Cause: String, Encodable, Sendable {
            case running
            case runnable
            case paging
            case reading
            case writing
            case idle
        }

        package let start: ResourceUsage
        let end: ResourceUsage

        var duration: Duration { start.at.duration(to: end.at) }
        var cpu: Duration { ResourceUsage.cpu(grown) }

        package func grown(_ counter: KeyPath<rusage_info_current, UInt64>) -> UInt64 { end.usage[keyPath: counter] - start.usage[keyPath: counter] }

        package var cause: Cause {
            let spent: [(cause: Cause, time: Duration)] = [
                (.running, cpu), (.runnable, ResourceUsage.elapsed(grown(\.ri_runnable_time))), (.paging, ResourceUsage.elapsed(grown(\.ri_page_wait_time_mach))),
            ]
            return switch (spent.max { left, right in left.time < right.time }, grown(\.ri_diskio_bytesread), grown(\.ri_diskio_byteswritten)) {
                case (.some(let longest), _, _) where longest.time > .zero && longest.time * 2 >= duration: longest.cause
                case (_, 0, 0): .idle
                case (_, let read, let written): read >= written ? .reading : .writing
            }
        }

        package func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode([.cause: cause, .duration: duration / .milliseconds(1)])
            try ResourceUsage.encode(counters: grown, into: &fields)
            try fields.encode(end, forKey: .end)
        }
    }

    private enum CodingKeys: CodingKey {
        case cause, duration, cpu, runnable, pageWait, cpuByQoS, diskBytesRead, diskBytesWritten, logicalBytesWritten, pageins, idleWakeups, interruptWakeups
        case instructions, cycles, performanceInstructions, performanceCycles, energyNanojoules, footprint, peakFootprint, neuralFootprint, threads, runningThreads, powerAssertions, end
    }

    private enum QoSClass: CodingKey, CaseIterable {
        case userInteractive
        case userInitiated
        case `default`
        case utility
        case background
        case maintenance
        case legacy

        var counter: KeyPath<rusage_info_current, UInt64> {
            switch self {
                case .userInteractive: \.ri_cpu_time_qos_user_interactive
                case .userInitiated: \.ri_cpu_time_qos_user_initiated
                case .default: \.ri_cpu_time_qos_default
                case .utility: \.ri_cpu_time_qos_utility
                case .background: \.ri_cpu_time_qos_background
                case .maintenance: \.ri_cpu_time_qos_maintenance
                case .legacy: \.ri_cpu_time_qos_legacy
            }
        }
    }

    package let usage: rusage_info_current
    let threads: Int
    let runningThreads: Int
    let powerAssertions: Result<[String: [String]], ProcessFailure>
    let at: SuspendingClock.Instant

    package static func == (left: Self, right: Self) -> Bool {
        let counted: Bool = withUnsafeBytes(of: left.usage) { bytes in withUnsafeBytes(of: right.usage) { others in unsafe bytes.elementsEqual(others) } }
        return counted && (left.threads, left.runningThreads, left.at) == (right.threads, right.runningThreads, right.at) && left.powerAssertions == right.powerAssertions
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try Self.encode(counters: { counter in usage[keyPath: counter] }, into: &fields)
        try fields.encode([
            .footprint: usage.ri_phys_footprint, .peakFootprint: usage.ri_lifetime_max_phys_footprint, .neuralFootprint: usage.ri_neural_footprint,
            .threads: threads, .runningThreads: runningThreads, .powerAssertions: EncodedResult(powerAssertions),
        ])
    }

    private static func encode(counters counter: (KeyPath<rusage_info_current, UInt64>) -> UInt64, into fields: inout KeyedEncodingContainer<CodingKeys>) throws {
        try fields.encode([
            .cpu: cpu(counter) / .milliseconds(1), .runnable: elapsed(counter(\.ri_runnable_time)) / .milliseconds(1),
            .pageWait: elapsed(counter(\.ri_page_wait_time_mach)) / .milliseconds(1),
        ])
        var cpuByQoS = fields.nestedContainer(keyedBy: QoSClass.self, forKey: .cpuByQoS)
        for qos in QoSClass.allCases { try cpuByQoS.encode(elapsed(counter(qos.counter)) / .milliseconds(1), forKey: qos) }
        try fields.encode([
            .diskBytesRead: counter(\.ri_diskio_bytesread), .diskBytesWritten: counter(\.ri_diskio_byteswritten), .logicalBytesWritten: counter(\.ri_logical_writes),
            .pageins: counter(\.ri_pageins), .idleWakeups: counter(\.ri_pkg_idle_wkups), .interruptWakeups: counter(\.ri_interrupt_wkups),
            .instructions: counter(\.ri_instructions), .cycles: counter(\.ri_cycles), .performanceInstructions: counter(\.ri_pinstructions),
            .performanceCycles: counter(\.ri_pcycles), .energyNanojoules: counter(\.ri_energy_nj),
        ])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension KeyedEncodingContainer {
    fileprivate mutating func encode(_ fields: KeyValuePairs<Key, any Encodable>) throws {
        for (key, value) in fields { try encode(value, forKey: key) }
    }
}

extension ResourceUsage {
    private static let timebase: mach_timebase_info_data_t = {
        var timebase = mach_timebase_info_data_t()
        _ = unsafe mach_timebase_info(&timebase)
        return timebase
    }()

    package static func elapsed(_ ticks: UInt64) -> Duration { .nanoseconds(ticks) * timebase.numer / timebase.denom }

    private static func cpu(_ counter: (KeyPath<rusage_info_current, UInt64>) -> UInt64) -> Duration { elapsed(counter(\.ri_user_time) + counter(\.ri_system_time)) }

    private static func assertions() -> Result<[NSNumber: AnyObject], ProcessFailure> {
        var table: Unmanaged<CFDictionary>?
        let read = unsafe IOPMCopyAssertionsByProcess(&table)
        let held = unsafe table?.takeRetainedValue() as? [NSNumber: AnyObject]
        return read == kIOReturnSuccess ? .success(held ?? [:]) : .failure(ProcessFailure(subject: "Power assertion read", reason: .mach(ProcessFailure.Status(kernel: read))))
    }

    package init(of instance: ProcessInstance) throws(Errno) {
        try self.init(of: instance, among: Self.assertions())
    }

    package static func all(of instances: some Sequence<ProcessInstance>) -> [ProcessInstance: Result<Self, Errno>] {
        let held = assertions()
        return Dictionary(instances.map { instance in (instance, Result { () throws(Errno) in try Self(of: instance, among: held) }) }) { first, _ in first }
    }

    private init(of instance: ProcessInstance, among assertions: Result<[NSNumber: AnyObject], ProcessFailure>) throws(Errno) {
        var usage = rusage_info_current()
        let status = withUnsafeMutablePointer(to: &usage) { usage in
            unsafe usage.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { buffer in unsafe proc_pid_rusage(instance.pid, RUSAGE_INFO_CURRENT, buffer) }
        }
        let failure = Errno(rawValue: errno)
        let task = try information(of: instance.pid, PROC_PIDTASKALLINFO, proc_taskallinfo())
        guard ProcessInstance(task.pbsd) == instance else { throw .noSuchProcess }
        guard status == 0 else { throw failure }
        self.init(
            usage: usage,
            threads: Int(task.ptinfo.pti_threadnum),
            runningThreads: Int(task.ptinfo.pti_numrunning),
            powerAssertions: assertions.map { (table: [NSNumber: AnyObject]) -> [String: [String]] in
                let held: [(type: String, name: String)] = (table[NSNumber(value: instance.pid)] as? [[String: Any]] ?? []).compactMap {
                    (assertion: [String: Any]) -> (type: String, name: String)? in
                    switch (assertion[kIOPMAssertionTypeKey], assertion[kIOPMAssertionNameKey], assertion[kIOPMAssertionLevelKey]) {
                        case (.some(let type as String), .some(let name as String), .some(let level as Int)) where level == kIOPMAssertionLevelOn: (type, name)
                        case _: nil
                    }
                }
                return Dictionary(grouping: held) { (entry: (type: String, name: String)) -> String in entry.type }
                    .mapValues { (entries: [(type: String, name: String)]) -> [String] in Set(entries.map(\.name)).sorted() }
            },
            at: .now,
        )
    }

    package func since(_ earlier: Self) -> Interval { Interval(start: earlier, end: self) }
}
