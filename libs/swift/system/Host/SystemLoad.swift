public import Darwin
public import Encoding
internal import System
internal import Processes

// --- [MODELS] --------------------------------------------------------------------------

public struct SystemLoad: Encodable, Sendable {
    public struct Interval: Encodable, Sendable {
        private enum CodingKeys: CodingKey { case processorIdle, processorsIdle, vmStatistics, end }

        public let start: SystemLoad
        public let end: SystemLoad

        private let ticks: [SIMD4<UInt64>]?

        public var processorIdle: Double? { ticks.flatMap { Self.idle($0.reduce(.zero, &+)) } }
        public var processorsIdle: [Double?] { ticks?.map(Self.idle) ?? end.processors.map { _ in nil } }
        public var vmStatistics: [String: Int64] {
            Dictionary(uniqueKeysWithValues: SystemLoad.vmDescriptors.map { key, read in (key, Int64(bitPattern: read(end.vmStatistics) &- read(start.vmStatistics))) })
        }

        private static func idle(_ ticks: SIMD4<UInt64>) -> Double? {
            let total: UInt64 = ticks.wrappedSum()
            return total == 0 ? nil : Double(ticks[Int(CPU_STATE_IDLE)]) / Double(total)
        }

        public init(start: SystemLoad, end: SystemLoad) {
            self.start = start
            self.end = end
            ticks = start.processors.count == end.processors.count ? zip(start.processors, end.processors).map { earlier, later in SIMD4(truncatingIfNeeded: later &- earlier) } : nil
        }

        public init(since start: SystemLoad) throws(DomainError<HostReason>) { try self.init(start: start, end: SystemLoad()) }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(processorIdle, forKey: .processorIdle)
            try container.encode(processorsIdle, forKey: .processorsIdle)
            try container.encode(vmStatistics, forKey: .vmStatistics)
            try container.encode(end, forKey: .end)
        }
    }

    private enum CodingKeys: CodingKey { case vmStatistics, swapUsage, memoryFreePercentage, loadAverage }

    fileprivate static let vmDescriptors: KeyValuePairs<String, @Sendable (vm_statistics64) -> UInt64> = [
        "free_count": { stats in UInt64(stats.free_count) }, "active_count": { stats in UInt64(stats.active_count) }, "inactive_count": { stats in UInt64(stats.inactive_count) },
        "wire_count": { stats in UInt64(stats.wire_count) }, "zero_fill_count": \.zero_fill_count, "reactivations": \.reactivations, "pageins": \.pageins, "pageouts": \.pageouts, "faults": \.faults,
        "cow_faults": \.cow_faults, "lookups": \.lookups, "hits": \.hits, "purges": \.purges, "purgeable_count": { stats in UInt64(stats.purgeable_count) },
        "speculative_count": { stats in UInt64(stats.speculative_count) }, "decompressions": \.decompressions, "compressions": \.compressions, "swapins": \.swapins, "swapouts": \.swapouts,
        "compressor_page_count": { stats in UInt64(stats.compressor_page_count) }, "throttled_count": { stats in UInt64(stats.throttled_count) },
        "external_page_count": { stats in UInt64(stats.external_page_count) }, "internal_page_count": { stats in UInt64(stats.internal_page_count) },
        "total_uncompressed_pages_in_compressor": \.total_uncompressed_pages_in_compressor, "swapped_count": { stats in UInt64(stats.swapped_count) }
    ]

    private static let swapDescriptors: KeyValuePairs<String, @Sendable (xsw_usage) -> UInt64> = [
        "xsu_total": \.xsu_total, "xsu_avail": \.xsu_avail, "xsu_used": \.xsu_used, "xsu_pagesize": { usage in UInt64(usage.xsu_pagesize) },
        "xsu_encrypted": { usage in usage.xsu_encrypted != 0 ? 1 : 0 }
    ]

    public let processors: [SIMD4<UInt32>]
    public let vmStatistics: vm_statistics64
    public let swapUsage: xsw_usage
    public let memoryFreePercentage: Int
    public let loadAverage: SIMD3<Double>

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.vmFields(of: vmStatistics), forKey: .vmStatistics)
        try container.encode(Self.swapFields(of: swapUsage), forKey: .swapUsage)
        try container.encode(memoryFreePercentage, forKey: .memoryFreePercentage)
        try container.encode(loadAverage, forKey: .loadAverage)
    }

    fileprivate static func vmFields(of stats: vm_statistics64) -> [String: UInt64] { Dictionary(uniqueKeysWithValues: vmDescriptors.map { key, read in (key, read(stats)) }) }

    private static func swapFields(of swap: xsw_usage) -> [String: UInt64] { Dictionary(uniqueKeysWithValues: swapDescriptors.map { key, read in (key, read(swap)) }) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SystemLoad {
    public init() throws(DomainError<HostReason>) {
        let host = Mach.Port<Mach.SendRight>(name: mach_host_self())
        let (processors, vmStatistics) = try host.withBorrowedName { name in Result { () throws(DomainError<HostReason>) in try Self.readHostMetrics(on: name) } }.get()
        let loadAverage: SIMD3<Double> = try withUnsafeTemporaryAllocation(of: Double.self, capacity: SIMD3<Double>.scalarCount) { buffer throws(DomainError<HostReason>) in
            switch buffer.baseAddress {
            case nil: throw DomainError<HostReason>(subject: "getloadavg", reason: .absent)
            case let base?:
                let sampled: Int32 = unsafe getloadavg(base, Int32(buffer.count))
                return switch Int(sampled) {
                case buffer.count: unsafe SIMD3(buffer[0], buffer[1], buffer[2])
                case ..<0: throw DomainError<HostReason>(subject: "getloadavg", reason: .system(Errno(rawValue: errno)))
                default: throw DomainError<HostReason>(subject: "getloadavg", reason: .size(expected: buffer.count, read: Int(sampled)))
                }
            }
        }
        try self.init(
            processors: processors, vmStatistics: vmStatistics, swapUsage: Sysctl.value([CTL_VM, VM_SWAPUSAGE], as: xsw_usage.self),
            memoryFreePercentage: Int(Sysctl.value("kern.memorystatus_level", as: UInt32.self)), loadAverage: loadAverage)
    }

    private static func readHostMetrics(on name: host_t) throws(DomainError<HostReason>) -> ([SIMD4<UInt32>], vm_statistics64) {
        let processorSubject = "host_processor_info \(processor_cpu_load_info.self)"
        var processorCount: natural_t = 0
        var loads: processor_info_array_t?
        var words: mach_msg_type_number_t = 0
        let loaded: kern_return_t = unsafe host_processor_info(name, PROCESSOR_CPU_LOAD_INFO, &processorCount, &loads, &words)
        let processors: [SIMD4<UInt32>]
        switch (loaded, unsafe loads) {
        case (KERN_SUCCESS, let loads?):
            let bytes = Int(words) * MemoryLayout<integer_t>.stride
            defer { _ = unsafe vm_deallocate(mach_task_self_, vm_address_t(bitPattern: loads), vm_size_t(bytes)) }
            let expected = Int(processorCount) * Int(CPU_STATE_MAX)
            switch Int(words) {
            case expected:
                processors = unsafe UnsafeRawBufferPointer(start: loads, count: bytes).withMemoryRebound(to: processor_cpu_load_info.self) { cpus in
                    unsafe cpus.map { cpu in SIMD4(cpu.cpu_ticks.0, cpu.cpu_ticks.1, cpu.cpu_ticks.2, cpu.cpu_ticks.3) }
                }
            default: throw DomainError<HostReason>(subject: processorSubject, reason: .size(expected: expected, read: Int(words)))
            }
        case (KERN_SUCCESS, nil): throw DomainError<HostReason>(subject: processorSubject, reason: .absent)
        default: throw DomainError<HostReason>(subject: processorSubject, reason: .mach(MachStatus(loaded)))
        }
        let statisticsSubject = "host_statistics64 \(vm_statistics64.self)"
        let capacity: Int = MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.stride
        var vmStatistics = vm_statistics64()
        var count = mach_msg_type_number_t(capacity)
        let read: kern_return_t = withUnsafeMutablePointer(to: &vmStatistics) { statistics in
            unsafe statistics.withMemoryRebound(to: integer_t.self, capacity: capacity) { words in unsafe host_statistics64(name, HOST_VM_INFO64, words, &count) }
        }
        let filled = Int(count) * MemoryLayout<integer_t>.stride
        return switch (read, filled) {
        case (KERN_SUCCESS, MemoryLayout<vm_statistics64>.size): (processors, vmStatistics)
        case (KERN_SUCCESS, _): throw DomainError<HostReason>(subject: statisticsSubject, reason: .size(expected: MemoryLayout<vm_statistics64>.size, read: filled))
        default: throw DomainError<HostReason>(subject: statisticsSubject, reason: .mach(MachStatus(read)))
        }
    }
}
