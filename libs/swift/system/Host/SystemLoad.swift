public import Darwin
internal import IOKit.pwr_mgt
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

        public func count<Value: FixedWidthInteger>(_ counter: KeyPath<SystemLoad, Value>) -> Int64 {
            Int64(truncatingIfNeeded: end[keyPath: counter]) &- Int64(truncatingIfNeeded: start[keyPath: counter])
        }

        private static func idle(_ ticks: SIMD4<UInt64>) -> Double? {
            let total: UInt64 = ticks.wrappedSum()
            return total == 0 ? nil : Double(ticks[Int(CPU_STATE_IDLE)]) / Double(total)
        }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(processorIdle, forKey: .processorIdle)
            try container.encode(processorsIdle, forKey: .processorsIdle)
            try container.encode(SystemLoad.pageCounters.mapValues { read in Int64(bitPattern: read(end.vmStatistics) &- read(start.vmStatistics)) }, forKey: .vmStatistics)
            try container.encode(end, forKey: .end)
        }
    }

    private enum CodingKeys: CodingKey {
        case vmStatistics
        case swapUsage
        case memoryFreePercentage
        case loadAverage
    }

    private static let pageCounters: [String: @Sendable (vm_statistics64) -> UInt64] = [
        "free_count": { stats in UInt64(stats.free_count) }, "active_count": { stats in UInt64(stats.active_count) }, "inactive_count": { stats in UInt64(stats.inactive_count) },
        "wire_count": { stats in UInt64(stats.wire_count) }, "zero_fill_count": \.zero_fill_count, "reactivations": \.reactivations, "pageins": \.pageins, "pageouts": \.pageouts, "faults": \.faults,
        "cow_faults": \.cow_faults, "lookups": \.lookups, "hits": \.hits, "purges": \.purges, "purgeable_count": { stats in UInt64(stats.purgeable_count) },
        "speculative_count": { stats in UInt64(stats.speculative_count) }, "decompressions": \.decompressions, "compressions": \.compressions, "swapins": \.swapins, "swapouts": \.swapouts,
        "compressor_page_count": { stats in UInt64(stats.compressor_page_count) }, "throttled_count": { stats in UInt64(stats.throttled_count) },
        "external_page_count": { stats in UInt64(stats.external_page_count) }, "internal_page_count": { stats in UInt64(stats.internal_page_count) },
        "total_uncompressed_pages_in_compressor": \.total_uncompressed_pages_in_compressor, "swapped_count": { stats in UInt64(stats.swapped_count) }
    ]

    private static let swapCounters: [String: @Sendable (xsw_usage) -> UInt64] = [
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
        try container.encode(Self.pageCounters.mapValues { read in read(vmStatistics) }, forKey: .vmStatistics)
        try container.encode(Self.swapCounters.mapValues { read in read(swapUsage) }, forKey: .swapUsage)
        try container.encode(memoryFreePercentage, forKey: .memoryFreePercentage)
        try container.encode(loadAverage, forKey: .loadAverage)
    }
}

extension SystemLoad {
    public init() throws(HostError) {
        let host = Mach.Port<Mach.SendRight>(name: mach_host_self())
        let (processors, vmStatistics) = try host.withBorrowedName { name in Result { () throws(HostError) in (try Self.processorTicks(on: name), try Self.vmStatistics(on: name)) } }.get()
        var averages = [Double](repeating: 0, count: SIMD3<Double>.scalarCount)
        try HostQuery.loadAverage.check(size: Int(unsafe getloadavg(&averages, Int32(averages.count))), expected: averages.count)
        try self.init(
            processors: processors, vmStatistics: vmStatistics, swapUsage: Sysctl("vm.swapusage").value(), memoryFreePercentage: Int(Sysctl("kern.memorystatus_level").value(as: UInt32.self)),
            loadAverage: SIMD3(averages))
    }

    private static func processorTicks(on host: host_t) throws(HostError) -> [SIMD4<UInt32>] {
        let query = HostQuery.processorLoad
        var (count, words) = (natural_t(), mach_msg_type_number_t())
        var loads: processor_info_array_t?
        try query.check(unsafe host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &count, &loads, &words))
        let ticks = try unsafe query.require(loads)
        let bytes = Int(words) * MemoryLayout<integer_t>.stride
        defer { _ = unsafe vm_deallocate(mach_task_self_, vm_address_t(bitPattern: ticks), vm_size_t(bytes)) }
        try query.check(size: Int(words), expected: Int(count) * Int(CPU_STATE_MAX))
        return unsafe UnsafeRawBufferPointer(start: ticks, count: bytes).withMemoryRebound(to: processor_cpu_load_info.self) { cpus in
            unsafe cpus.map { cpu in SIMD4(cpu.cpu_ticks.0, cpu.cpu_ticks.1, cpu.cpu_ticks.2, cpu.cpu_ticks.3) }
        }
    }

    private static func vmStatistics(on host: host_t) throws(HostError) -> vm_statistics64 {
        let words = MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.stride
        var filled = mach_msg_type_number_t(words)
        let statistics: vm_statistics64 = try unsafe readKernel { buffer throws(HostError) in
            try HostQuery.vmStatistics.check(unsafe host_statistics64(host, HOST_VM_INFO64, buffer.baseAddress?.assumingMemoryBound(to: integer_t.self), &filled))
        }
        try HostQuery.vmStatistics.check(size: Int(filled), expected: words)
        return statistics
    }
}
