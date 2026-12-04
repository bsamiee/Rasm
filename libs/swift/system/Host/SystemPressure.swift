import AsyncAlgorithms
import Concurrency
package import Darwin
@unsafe @preconcurrency import Dispatch
import Encoding
import Foundation
import IOKit.pwr_mgt
import Processes
import libkern.OSThermalNotification

// --- [MODELS] --------------------------------------------------------------------------

package struct SystemPressure: Encodable, Equatable, Sendable {
    private enum CodingKeys: CodingKey {
        case memory, thermal, advisory, lowPowerMode
    }

    let memory: DispatchSource.MemoryPressureEvent
    let thermal: OSThermalPressureLevel
    let advisory: Result<[String: Int], HostFailure>
    let lowPowerMode: Bool

    private static let thermals: [OSThermalPressureLevel: String] = [
        kOSThermalPressureLevelNominal: "nominal", kOSThermalPressureLevelModerate: "moderate", kOSThermalPressureLevelHeavy: "heavy",
        kOSThermalPressureLevelTrapping: "trapping", kOSThermalPressureLevelSleeping: "sleeping",
    ]
    private static let advisories: [Int: String] = [kIOSystemLoadAdvisoryLevelBad: "bad", kIOSystemLoadAdvisoryLevelOK: "ok", kIOSystemLoadAdvisoryLevelGreat: "great"]

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(memory.description, forKey: .memory)
        try fields.encode(Self.thermals[thermal] ?? String(thermal.rawValue), forKey: .thermal)
        try fields.encode(
            EncodedResult(advisory.map { (levels: [String: Int]) -> [String: String] in levels.mapValues { (level: Int) -> String in Self.advisories[level] ?? String(level) } }),
            forKey: .advisory,
        )
        try fields.encode(lowPowerMode, forKey: .lowPowerMode)
    }
}

extension SystemPressure {
    init() throws(HostFailure) {
        let thermal: UInt64
        do throws(DarwinNotificationFailure) {
            thermal = try DarwinNotification(name: unsafe String(cString: kOSThermalNotificationPressureLevelName)).state
        } catch {
            throw HostFailure(subject: String(describing: Self.self), reason: .notify(error))
        }
        try self.init(
            memory: DispatchSource.MemoryPressureEvent(rawValue: UInt(sysctlValue("kern.memorystatus_vm_pressure_level", UInt32()))),
            thermal: OSThermalPressureLevel(rawValue: UInt32(truncatingIfNeeded: thermal)),
            advisory: Result { () throws(HostFailure) -> [String: Int] in
                guard let detailed: CFDictionary = unsafe IOCopySystemLoadAdvisoryDetailed()?.takeRetainedValue() else {
                    throw HostFailure(subject: "IOCopySystemLoadAdvisoryDetailed", reason: .absent)
                }
                guard let levels = detailed as? [String: Int] else { throw HostFailure(subject: "IOCopySystemLoadAdvisoryDetailed", reason: .unparsable(String(describing: detailed))) }
                return levels
            },
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
        )
    }

    package static func changes() throws(HostFailure) -> some AsyncSequence<Result<Self, HostFailure>, Never> & Sendable {
        let advised: AsyncStream<Void>
        let thermal: AsyncStream<Void>
        do throws(DarwinNotificationFailure) {
            advised = try DarwinNotification(name: kIOSystemLoadAdvisoryNotifyName).notifications()
            thermal = try DarwinNotification(name: unsafe String(cString: kOSThermalNotificationPressureLevelName)).notifications()
        } catch {
            throw HostFailure(subject: String(describing: Self.self), reason: .notify(error))
        }
        let (pressed, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeMemoryPressureSource(eventMask: .all, queue: .global())
        source.setEventHandler { signal.yield() }
        signal.onTermination = { _ in source.cancel() }
        source.activate()
        let lowPowerMode = NotificationCenter.default.messages(of: ProcessInfo.processInfo, for: .powerStateDidChange).map { (_: ProcessInfo.PowerStateDidChangeMessage) -> Void in () }
        return chain([()].async, merge(merge(pressed, advised, thermal), lowPowerMode))
            .map { (_: Void) -> Result<Self, HostFailure> in Result { () throws(HostFailure) in try Self() } }
            .removeDuplicates()
    }
}

package struct SystemLoad: Encodable, Sendable {
    package struct Interval: Encodable, Sendable {
        private enum CodingKeys: CodingKey {
            case processorIdle, processorsIdle, vmStatistics, end
        }

        let start: SystemLoad
        let end: SystemLoad

        private var ticks: [SIMD4<UInt64>] {
            zip(start.processors, end.processors).map { (earlier: SIMD4<UInt32>, later: SIMD4<UInt32>) -> SIMD4<UInt64> in SIMD4(truncatingIfNeeded: later &- earlier) }
        }

        var processorIdle: Double? { Self.idle(ticks.reduce(.zero, &+)) }
        var processorsIdle: [Double?] { ticks.map(Self.idle) }
        var vmStatistics: [String: Int64] { fields(of: end.vmStatistics).merging(fields(of: start.vmStatistics)) { (later: Int64, earlier: Int64) -> Int64 in later &- earlier } }

        private static func idle(_ ticks: SIMD4<UInt64>) -> Double? {
            let total: UInt64 = ticks.wrappedSum()
            return total == 0 ? nil : Double(ticks[Int(CPU_STATE_IDLE)]) / Double(total)
        }

        package func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(processorIdle, forKey: .processorIdle)
            try container.encode(processorsIdle, forKey: .processorsIdle)
            try container.encode(vmStatistics, forKey: .vmStatistics)
            try container.encode(end, forKey: .end)
        }
    }

    private enum CodingKeys: CodingKey {
        case vmStatistics, swapUsage, memoryFreePercentage, loadAverage
    }

    package let processors: [SIMD4<UInt32>]
    package let vmStatistics: vm_statistics64
    package let swapUsage: xsw_usage
    package let memoryFreePercentage: Int
    package let loadAverage: SIMD3<Double>

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fields(of: vmStatistics), forKey: .vmStatistics)
        try container.encode(fields(of: swapUsage), forKey: .swapUsage)
        try container.encode(memoryFreePercentage, forKey: .memoryFreePercentage)
        try container.encode(loadAverage, forKey: .loadAverage)
    }
}

extension SystemLoad {
    package init() throws(HostFailure) {
        let host: host_t = mach_host_self()
        defer { _ = unsafe mach_port_deallocate(mach_task_self_, host) }
        let processorSubject = "host_processor_info \(processor_cpu_load_info.self)"
        var processorCount: natural_t = 0
        var loads: processor_info_array_t?
        var words: mach_msg_type_number_t = 0
        let loaded: kern_return_t = unsafe host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &processorCount, &loads, &words)
        guard loaded == KERN_SUCCESS else { throw HostFailure(subject: processorSubject, reason: .mach(ProcessFailure.Status(kernel: loaded))) }
        defer { _ = unsafe vm_deallocate(mach_task_self_, vm_address_t(bitPattern: loads), vm_size_t(words) * vm_size_t(MemoryLayout<integer_t>.stride)) }
        let expected: Int = Int(processorCount) * Int(CPU_STATE_MAX)
        guard Int(words) == expected else { throw HostFailure(subject: processorSubject, reason: .size(expected: expected, read: Int(words))) }
        let processors: [SIMD4<UInt32>] = unsafe UnsafeRawBufferPointer(start: loads, count: Int(words) * MemoryLayout<integer_t>.stride).withMemoryRebound(to: processor_cpu_load_info.self) {
            (cpus: UnsafeBufferPointer<processor_cpu_load_info>) -> [SIMD4<UInt32>] in
            unsafe cpus.map { (cpu: processor_cpu_load_info) -> SIMD4<UInt32> in SIMD4(cpu.cpu_ticks.0, cpu.cpu_ticks.1, cpu.cpu_ticks.2, cpu.cpu_ticks.3) }
        }
        let statisticsSubject = "host_statistics64 \(vm_statistics64.self)"
        let capacity: Int = MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.stride
        var vmStatistics = vm_statistics64()
        var count = mach_msg_type_number_t(capacity)
        let read: kern_return_t = withUnsafeMutablePointer(to: &vmStatistics) { (statistics: UnsafeMutablePointer<vm_statistics64>) -> kern_return_t in
            unsafe statistics.withMemoryRebound(to: integer_t.self, capacity: capacity) { (words: UnsafeMutablePointer<integer_t>) -> kern_return_t in
                unsafe host_statistics64(host, HOST_VM_INFO64, words, &count)
            }
        }
        guard read == KERN_SUCCESS else { throw HostFailure(subject: statisticsSubject, reason: .mach(ProcessFailure.Status(kernel: read))) }
        let filled: Int = Int(count) * MemoryLayout<integer_t>.stride
        guard filled == MemoryLayout<vm_statistics64>.size else { throw HostFailure(subject: statisticsSubject, reason: .size(expected: MemoryLayout<vm_statistics64>.size, read: filled)) }
        var averages: [Double] = Array(repeating: 0, count: SIMD3<Double>.scalarCount)
        let sampled: Int32 = unsafe getloadavg(&averages, Int32(averages.count))
        guard sampled == averages.count else { throw HostFailure(subject: "getloadavg", reason: .size(expected: averages.count, read: Int(sampled))) }
        try self.init(
            processors: processors,
            vmStatistics: vmStatistics,
            swapUsage: sysctlValue([CTL_VM, VM_SWAPUSAGE], xsw_usage()),
            memoryFreePercentage: Int(sysctlValue("kern.memorystatus_level", UInt32())),
            loadAverage: SIMD3(averages),
        )
    }
}

extension SystemLoad.Interval {
    package init(since start: SystemLoad) throws(HostFailure) {
        try self.init(start: start, end: SystemLoad())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func fields(of value: some BitwiseCopyable) -> [String: Int64] {
    Dictionary(
        uniqueKeysWithValues: Mirror(reflecting: value).children.compactMap { (child: Mirror.Child) -> (String, Int64)? in
            guard let label = child.label, let count = child.value as? any BinaryInteger else { return nil }
            return (label, Int64(truncatingIfNeeded: count))
        }
    )
}
