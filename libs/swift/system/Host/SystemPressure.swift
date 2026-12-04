import AsyncAlgorithms
import Concurrency
package import Darwin
@unsafe @preconcurrency import Dispatch
import Encoding
import Foundation
import IOKit.pwr_mgt
package import Processes
import System

// --- [MODELS] --------------------------------------------------------------------------

package struct SystemPressure: Encodable, Equatable, Sendable {
    private enum CodingKeys: CodingKey {
        case memory, memoryFreePercentage, thermal, advisory
    }

    let memory: DispatchSource.MemoryPressureEvent
    let memoryFreePercentage: Int
    let thermal: ProcessInfo.ThermalState
    let advisory: [String: Int]?

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(memory.description, forKey: .memory)
        try fields.encode(memoryFreePercentage, forKey: .memoryFreePercentage)
        let thermal: String =
            switch thermal {
                case .nominal: "nominal"
                case .fair: "fair"
                case .serious: "serious"
                case .critical: "critical"
                @unknown default: String(thermal.rawValue)
            }
        try fields.encode(thermal, forKey: .thermal)
        let advisory: [String: String]? = advisory?.mapValues { level in
            switch level {
                case kIOSystemLoadAdvisoryLevelBad: "bad"
                case kIOSystemLoadAdvisoryLevelOK: "ok"
                case kIOSystemLoadAdvisoryLevelGreat: "great"
                default: String(level)
            }
        }
        try fields.encodeIfPresent(advisory, forKey: .advisory)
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
        case vmStatistics, swapUsage, loadAverage
    }

    package let processors: [SIMD4<UInt32>]
    package let vmStatistics: vm_statistics64
    package let swapUsage: xsw_usage
    package let loadAverage: SIMD3<Double>

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fields(of: vmStatistics), forKey: .vmStatistics)
        try container.encode(fields(of: swapUsage), forKey: .swapUsage)
        try container.encode(loadAverage, forKey: .loadAverage)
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

extension SystemPressure {
    init() throws(ProcessFailure) {
        try self.init(
            memory: DispatchSource.MemoryPressureEvent(rawValue: UInt(sysctl("kern.memorystatus_vm_pressure_level", as: UInt32.self))),
            memoryFreePercentage: Int(sysctl("kern.memorystatus_level", as: UInt32.self)),
            thermal: ProcessInfo.processInfo.thermalState,
            advisory: unsafe IOCopySystemLoadAdvisoryDetailed()?.takeRetainedValue() as? [String: Int],
        )
    }

    package static func changes() -> some AsyncSequence<Result<Self, ProcessFailure>, Never> & Sendable {
        let (pushed, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeMemoryPressureSource(eventMask: .all, queue: .global())
        source.setEventHandler { signal.yield() }
        signal.onTermination = { _ in source.cancel() }
        source.activate()
        let advised = DarwinNotification(name: kIOSystemLoadAdvisoryNotifyName).notifications()
            .map { (delivered: Result<UInt64, DarwinNotificationFailure>) -> Result<Void, ProcessFailure> in
                delivered.map { (_: UInt64) -> Void in () }.mapError { (refused: DarwinNotificationFailure) -> ProcessFailure in ProcessFailure(subject: refused.subject, reason: .notify(refused)) }
            }
        let thermal = NotificationCenter.default.messages(of: ProcessInfo.processInfo, for: .thermalStateDidChange).map { (_: ProcessInfo.ThermalStateDidChangeMessage) -> Void in () }
        return combineLatest(chain(advised, [Result<Void, ProcessFailure>.success(())].async), chain([()].async, merge(pushed, thermal)))
            .map { (advisory: Result<Void, ProcessFailure>, _: Void) -> Result<Self, ProcessFailure> in
                advisory.flatMap { (_: Void) -> Result<Self, ProcessFailure> in Result { () throws(ProcessFailure) in try Self() } }
            }
            .removeDuplicates()
    }
}

extension SystemLoad {
    package init() throws(ProcessFailure) {
        let host: host_t = mach_host_self()
        defer { _ = unsafe mach_port_deallocate(mach_task_self_, host) }
        let processorSubject = "host_processor_info \(processor_cpu_load_info.self)"
        var (processorCount, loads, words): (natural_t, processor_info_array_t?, mach_msg_type_number_t) = (0, nil, 0)
        let loaded: kern_return_t = unsafe host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &processorCount, &loads, &words)
        guard loaded == KERN_SUCCESS else { throw ProcessFailure(subject: processorSubject, reason: .mach(ProcessFailure.Status(kernel: loaded))) }
        defer { _ = unsafe vm_deallocate(mach_task_self_, vm_address_t(bitPattern: loads), vm_size_t(words) * vm_size_t(MemoryLayout<integer_t>.stride)) }
        let ticks: Data = unsafe Data(UnsafeRawBufferPointer(start: loads, count: Int(words) * MemoryLayout<integer_t>.stride))
        guard ticks.count == Int(processorCount) * MemoryLayout<processor_cpu_load_info>.stride else {
            throw ProcessFailure(subject: processorSubject, reason: .corrupt(CocoaError(.coderReadCorrupt) as NSError))
        }
        let statisticsSubject = "host_statistics64 \(vm_statistics64.self)"
        var statistics = Data(count: MemoryLayout<vm_statistics64>.size)
        var count = mach_msg_type_number_t(statistics.count / MemoryLayout<integer_t>.stride)
        let read: kern_return_t = unsafe statistics.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> kern_return_t in
            unsafe buffer.withMemoryRebound(to: integer_t.self) { (integers: UnsafeMutableBufferPointer<integer_t>) -> kern_return_t in
                unsafe host_statistics64(host, HOST_VM_INFO64, integers.baseAddress, &count)
            }
        }
        guard read == KERN_SUCCESS else { throw ProcessFailure(subject: statisticsSubject, reason: .mach(ProcessFailure.Status(kernel: read))) }
        let filled: Data = statistics.prefix(Int(count) * MemoryLayout<integer_t>.stride)
        guard let vmStatistics = filled.bytes.loadUnaligned(fromByteOffset: 0, as: vm_statistics64.self) else {
            throw ProcessFailure(subject: statisticsSubject, reason: .corrupt(CocoaError(.coderReadCorrupt) as NSError))
        }
        var averages: [Double] = Array(repeating: 0, count: SIMD3<Double>.scalarCount)
        let sampled: Int32 = unsafe getloadavg(&averages, Int32(averages.count))
        guard sampled == averages.count else { throw ProcessFailure(subject: "getloadavg", reason: .system(Errno(rawValue: errno))) }
        try self.init(
            processors: (0..<Int(processorCount)).compactMap { (index: Int) -> SIMD4<UInt32>? in
                ticks.bytes.loadUnaligned(fromByteOffset: index * MemoryLayout<processor_cpu_load_info>.stride, as: processor_cpu_load_info.self).map {
                    (load: processor_cpu_load_info) -> SIMD4<UInt32> in
                    SIMD4(load.cpu_ticks.0, load.cpu_ticks.1, load.cpu_ticks.2, load.cpu_ticks.3)
                }
            },
            vmStatistics: vmStatistics,
            swapUsage: sysctl("vm.swapusage", as: xsw_usage.self),
            loadAverage: SIMD3(averages),
        )
    }
}

extension SystemLoad.Interval {
    package init(since start: SystemLoad) throws(ProcessFailure) {
        try self.init(start: start, end: SystemLoad())
    }
}
