public import Darwin
internal import IOKit.pwr_mgt
internal import Files
internal import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct SystemLoad: Encodable, Sendable {
    public enum Advisory: UInt64, CaseIterable, DarwinNotification.State {
        case bad = 1
        case ok
        case great

        public enum Constraint: Hashable, Sendable {
            case user
            case battery
            case thermal
        }

        public static let notification = DarwinNotification(name: kIOSystemLoadAdvisoryNotifyName)

        public static func constraints() throws(HostError) -> [Constraint: Self] {
            let query = HostQuery.loadAdvisory
            let levels: [String: Int] = try unsafe query.decode(query.require(IOCopySystemLoadAdvisoryDetailed()?.takeRetainedValue()))
            return [.user: kIOSystemLoadAdvisoryUserLevelKey, .battery: kIOSystemLoadAdvisoryBatteryLevelKey, .thermal: kIOSystemLoadAdvisoryThermalLevelKey].compactMapValues { key in
                levels[key].flatMap { level in UInt64(exactly: level) }.flatMap(Self.init(rawValue:))
            }
        }
    }

    public struct Interval: Encodable, Sendable {
        private enum CodingKeys: CodingKey {
            case processorIdle
            case processorsIdle
            case vmStatistics
            case end
        }

        public let start: SystemLoad
        public let end: SystemLoad

        private let ticks: [SIMD4<UInt64>]?

        public init(start: SystemLoad, end: SystemLoad) {
            self.start = start
            self.end = end
            ticks = start.processors.count == end.processors.count ? zip(start.processors, end.processors).map { earlier, later in SIMD4(truncatingIfNeeded: later &- earlier) } : nil
        }

        public init(since start: SystemLoad) throws(HostError) { try self.init(start: start, end: SystemLoad()) }

        public var processorIdle: Double? { ticks.flatMap { Self.idle($0.reduce(.zero, &+)) } }
        public var processorsIdle: [Double?] { ticks?.map(Self.idle) ?? end.processors.map { _ in nil } }
        public var vmStatistics: [String: Int64] {
            Dictionary(uniqueKeysWithValues: SystemLoad.vmDescriptors.map { key, read in (key, Int64(bitPattern: read(end.vmStatistics) &- read(start.vmStatistics))) })
        }

        private static func idle(_ ticks: SIMD4<UInt64>) -> Double? {
            let total: UInt64 = ticks.wrappedSum()
            return total == 0 ? nil : Double(ticks[Int(CPU_STATE_IDLE)]) / Double(total)
        }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(processorIdle, forKey: .processorIdle)
            try container.encode(processorsIdle, forKey: .processorsIdle)
            try container.encode(vmStatistics, forKey: .vmStatistics)
            try container.encode(end, forKey: .end)
        }
    }

    private enum CodingKeys: CodingKey {
        case vmStatistics
        case swapUsage
        case memoryFreePercentage
        case loadAverage
    }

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

    public func encode(to encoder: any Encoder) throws(any Error) {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.vmFields(of: vmStatistics), forKey: .vmStatistics)
        try container.encode(Self.swapFields(of: swapUsage), forKey: .swapUsage)
        try container.encode(memoryFreePercentage, forKey: .memoryFreePercentage)
        try container.encode(loadAverage, forKey: .loadAverage)
    }

    fileprivate static func vmFields(of stats: vm_statistics64) -> [String: UInt64] { Dictionary(uniqueKeysWithValues: vmDescriptors.map { key, read in (key, read(stats)) }) }

    private static func swapFields(of swap: xsw_usage) -> [String: UInt64] { Dictionary(uniqueKeysWithValues: swapDescriptors.map { key, read in (key, read(swap)) }) }
}

extension SystemLoad {
    public init() throws(HostError) {
        let host = Mach.Port<Mach.SendRight>(name: mach_host_self())
        let (processors, vmStatistics) = try host.withBorrowedName { name in Result { () throws(HostError) in try Self.readHostMetrics(on: name) } }.get()
        var averages = [Double](repeating: 0, count: SIMD3<Double>.scalarCount)
        switch unsafe Int(getloadavg(&averages, Int32(averages.count))) {
        case averages.count: ()
        case let sampled: throw .size(.loadAverage, expected: averages.count, read: sampled)
        }
        try self.init(
            processors: processors, vmStatistics: vmStatistics, swapUsage: Sysctl("vm.swapusage").value(), memoryFreePercentage: Int(Sysctl("kern.memorystatus_level").value(as: UInt32.self)),
            loadAverage: SIMD3(averages))
    }

    private static func readHostMetrics(on name: host_t) throws(HostError) -> ([SIMD4<UInt32>], vm_statistics64) {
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
            default: throw HostError.size(.processorLoad, expected: expected, read: Int(words))
            }
        case (KERN_SUCCESS, nil): throw HostError.absent(.processorLoad)
        default: throw HostError.mach(.processorLoad, MachStatus(loaded))
        }
        let capacity: Int = MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.stride
        var vmStatistics = vm_statistics64()
        var count = mach_msg_type_number_t(capacity)
        let read: kern_return_t = withUnsafeMutablePointer(to: &vmStatistics) { statistics in
            unsafe statistics.withMemoryRebound(to: integer_t.self, capacity: capacity) { words in unsafe host_statistics64(name, HOST_VM_INFO64, words, &count) }
        }
        let filled = Int(count) * MemoryLayout<integer_t>.stride
        return switch (read, filled) {
        case (KERN_SUCCESS, MemoryLayout<vm_statistics64>.size): (processors, vmStatistics)
        case (KERN_SUCCESS, _): throw HostError.size(.vmStatistics, expected: MemoryLayout<vm_statistics64>.size, read: filled)
        default: throw HostError.mach(.vmStatistics, MachStatus(read))
        }
    }
}
