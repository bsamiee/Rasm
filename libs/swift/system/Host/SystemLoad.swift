internal import Concurrency
public import Darwin
internal import Encoding
internal import Files
internal import IOKit.pwr_mgt
internal import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct SystemLoad: Encodable, Sendable {
    public struct CPUCounters: Equatable, Sendable {
        public let userTime: Duration
        public let systemTime: Duration
        public let idleTime: Duration
        public let cycles: UInt64?
        public let instructions: UInt64?
        public let energyNanojoules: UInt64?

        public static var current: Self {
            get throws(HostError) {
                let query = HostQuery.systemLoad
                let counters = try SystemLoad.withHost { host throws(HostError) in
                    try SystemLoad.statistics(on: host, flavor: HOST_CPU_COUNTERS_INFO, as: host_cpu_counters_info.self, for: query).record
                }
                let timebase = try query.require(mach_timebase_info_data_t.current)
                func time(_ ticks: UInt64) -> Duration { timebase.duration(forTicks: Int128(ticks)) }
                func supported(_ count: UInt64) -> UInt64? { count == 0 ? nil : count }
                return Self(
                    userTime: time(counters.user_time_mach), systemTime: time(counters.system_time_mach), idleTime: time(counters.idle_time_mach), cycles: supported(counters.cycles),
                    instructions: supported(counters.instructions), energyNanojoules: supported(counters.energy_nj))
            }
        }

        public func since(_ earlier: Self) -> Self? {
            func count(_ field: KeyPath<Self, UInt64?>) -> UInt64? { earlier[keyPath: field].flatMap { start in self[keyPath: field].map { end in end &- start } } }
            let (user, system, idle) = (userTime - earlier.userTime, systemTime - earlier.systemTime, idleTime - earlier.idleTime)
            return user >= .zero && system >= .zero && idle >= .zero
                ? Self(userTime: user, systemTime: system, idleTime: idle, cycles: count(\.cycles), instructions: count(\.instructions), energyNanojoules: count(\.energyNanojoules)) : nil
        }
    }

    public struct CPULimits: Equatable, Sendable {
        public let speedPercentage: UInt?
        public let processorCount: UInt?
        public let schedulerTimePercentage: UInt?

        init(_ properties: [String: Any]) throws(HostError) {
            let query = HostQuery.powerManagement
            func percentage(_ key: String) throws(HostError) -> UInt? {
                try properties[key].map { raw throws(HostError) in
                    let value: UInt = try query.decode(raw)
                    try HostError.require(value <= 100, .outOfRange(query, Double(value)))
                    return value
                }
            }
            speedPercentage = try percentage(kIOPMCPUPowerLimitProcessorSpeedKey)
            processorCount = try properties[kIOPMCPUPowerLimitProcessorCountKey].map(query.decode)
            schedulerTimePercentage = try percentage(kIOPMCPUPowerLimitSchedulerTimeKey)
        }

        public static var current: Self { get throws(HostError) { try Self(unsafe HostQuery.powerManagement.powerTable(IOPMCopyCPUPowerStatus)) } }

        public static func changes() throws(HostError) -> some AsyncSequence<Result<Self, HostError>, Never> & Sendable {
            try DarwinNotification.readings(after: [kIOPMCPUPowerNotificationKey]) { Result { () throws(HostError) in try current } }
        }
    }

    public enum Advisory: CaseIterable, DarwinNotification.State {
        case bad
        case ok
        case great

        public enum Constraint: Hashable, Sendable {
            case user
            case battery
            case thermal
            case combined
        }

        public static let notification = DarwinNotification(name: kIOSystemLoadAdvisoryNotifyName)

        public var rawValue: UInt64 {
            switch self {
            case .bad: UInt64(kIOSystemLoadAdvisoryLevelBad)
            case .ok: UInt64(kIOSystemLoadAdvisoryLevelOK)
            case .great: UInt64(kIOSystemLoadAdvisoryLevelGreat)
            }
        }

        public static func constraints() throws(HostError) -> [Constraint: Result<Self, HostError>] {
            try constraints(in: unsafe HostQuery.systemLoad.decode(IOCopySystemLoadAdvisoryDetailed()?.takeRetainedValue()))
        }

        static func constraints(in levels: [String: Any]) -> [Constraint: Result<Self, HostError>] {
            let keys: [Constraint: String] = [
                .user: kIOSystemLoadAdvisoryUserLevelKey, .battery: kIOSystemLoadAdvisoryBatteryLevelKey, .thermal: kIOSystemLoadAdvisoryThermalLevelKey,
                .combined: kIOSystemLoadAdvisoryCombinedLevelKey
            ]
            return keys.compactMapValues { key in
                levels[key].map { level in
                    Result { () throws(HostError) in
                        let query = HostQuery.advisoryField(key)
                        let value: UInt64 = try query.decode(level)
                        return try HostError.require(Self(rawValue: value), or: .unrecognized(query, String(value)))
                    }
                }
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
        public let processorIdle: Double?
        public let processorsIdle: [Double?]

        public init(start: SystemLoad, end: SystemLoad) {
            let ticks = start.processors.count == end.processors.count ? zip(start.processors, end.processors).map { earlier, later in SIMD4<UInt64>(truncatingIfNeeded: later &- earlier) } : nil
            (self.start, self.end) = (start, end)
            processorIdle = ticks.flatMap { ticks in Self.idle(ticks.reduce(.zero, &+)) }
            processorsIdle = ticks?.map(Self.idle) ?? end.processors.map { _ in nil }
        }

        public init(since start: SystemLoad) throws(HostError) { try self.init(start: start, end: SystemLoad()) }

        public func count<Value: FixedWidthInteger>(_ counter: KeyPath<SystemLoad, Value>) -> Int64 {
            Int64(truncatingIfNeeded: end[keyPath: counter]) &- Int64(truncatingIfNeeded: start[keyPath: counter])
        }

        public func count<Value: FixedWidthInteger>(_ counter: KeyPath<vm_statistics64, Value>) -> Int64? {
            start[counter].flatMap { earlier in end[counter].map { later in Int64(truncatingIfNeeded: later) &- Int64(truncatingIfNeeded: earlier) } }
        }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(processorIdle, forKey: .processorIdle)
            try container.encode(processorsIdle, forKey: .processorsIdle)
            var changes = container.nestedContainer(keyedBy: StringCodingKey.self, forKey: .vmStatistics)
            try SystemLoad.fields32.forEach { name, field in try changes.encodeIfPresent(count(field), forKey: name) }
            try SystemLoad.fields64.forEach { name, field in try changes.encodeIfPresent(count(field), forKey: name) }
            try container.encode(end, forKey: .end)
        }

        private static func idle(_ ticks: SIMD4<UInt64>) -> Double? {
            let total: UInt64 = ticks.wrappedSum()
            return total == 0 ? nil : Double(ticks[Int(CPU_STATE_IDLE)]) / Double(total)
        }
    }

    private enum CodingKeys: CodingKey {
        case vmStatistics
        case swapUsage
        case memoryFreePercentage
        case loadAverage
    }

    private static let fields32: [(StringCodingKey, any KeyPath<vm_statistics64, UInt32> & Sendable)] = [
        ("free_count", \.free_count), ("active_count", \.active_count), ("inactive_count", \.inactive_count), ("wire_count", \.wire_count), ("purgeable_count", \.purgeable_count),
        ("speculative_count", \.speculative_count), ("compressor_page_count", \.compressor_page_count), ("throttled_count", \.throttled_count), ("external_page_count", \.external_page_count),
        ("internal_page_count", \.internal_page_count)
    ]

    private static let fields64: [(StringCodingKey, any KeyPath<vm_statistics64, UInt64> & Sendable)] = [
        ("zero_fill_count", \.zero_fill_count), ("reactivations", \.reactivations), ("pageins", \.pageins), ("pageouts", \.pageouts), ("faults", \.faults), ("cow_faults", \.cow_faults),
        ("lookups", \.lookups), ("hits", \.hits), ("purges", \.purges), ("decompressions", \.decompressions), ("compressions", \.compressions), ("swapins", \.swapins), ("swapouts", \.swapouts),
        ("total_uncompressed_pages_in_compressor", \.total_uncompressed_pages_in_compressor), ("swapped_count", \.swapped_count), ("total_tag_storage_pages", \.total_tag_storage_pages),
        ("nontag_pageable_tag_storage_pages", \.nontag_pageable_tag_storage_pages), ("nontag_wired_tag_storage_pages", \.nontag_wired_tag_storage_pages),
        ("free_tag_storage_pages", \.free_tag_storage_pages), ("tag_storing_tag_storage_pages", \.tag_storing_tag_storage_pages), ("total_tagged_pages", \.total_tagged_pages),
        ("resident_tagged_pages", \.resident_tagged_pages), ("compressed_tagged_pages", \.compressed_tagged_pages), ("tagged_compressions", \.tagged_compressions),
        ("tagged_decompressions", \.tagged_decompressions), ("compressed_tag_storage_bytes", \.compressed_tag_storage_bytes), ("speculative_pages_created", \.speculative_pages_created),
        ("speculative_pages_activated", \.speculative_pages_activated), ("swap_count", \.swap_count), ("empty_tag_storing_tag_storage_pages", \.empty_tag_storing_tag_storage_pages),
        ("executable_count", \.executable_count), ("shared_region_count", \.shared_region_count), ("boot_stolen_count", \.boot_stolen_count), ("secluded_count", \.secluded_count),
        ("active_internal_count", \.active_internal_count), ("inactive_internal_count", \.inactive_internal_count), ("active_external_count", \.active_external_count),
        ("inactive_external_count", \.inactive_external_count), ("purgeable_pageable_count", \.purgeable_pageable_count), ("purgeable_wired_count", \.purgeable_wired_count),
        ("background_internal_count", \.background_internal_count), ("background_external_count", \.background_external_count), ("donated_count", \.donated_count),
        ("realtime_count", \.realtime_count), ("max_mem_count", \.max_mem_count), ("phantom_ghosts_found", \.phantom_ghosts_found), ("phantom_ghosts_added", \.phantom_ghosts_added)
    ]

    public let processors: [SIMD4<UInt32>]
    public let swapUsage: xsw_usage
    public let memoryFreePercentage: Result<Int, HostError>
    public let loadAverage: SIMD3<Double>
    private let statistics: vm_statistics64
    private let statisticsSize: Int

    init(
        processors: [SIMD4<UInt32>], vmStatistics: vm_statistics64, statisticsSize: Int = MemoryLayout<vm_statistics64>.size, swapUsage: xsw_usage, memoryFreePercentage: Result<Int, HostError>,
        loadAverage: SIMD3<Double>
    ) {
        (self.processors, statistics, self.statisticsSize) = (processors, vmStatistics, statisticsSize)
        (self.swapUsage, self.memoryFreePercentage, self.loadAverage) = (swapUsage, memoryFreePercentage, loadAverage)
    }

    public var vmStatistics: vm_statistics64? { statisticsSize == MemoryLayout<vm_statistics64>.size ? statistics : nil }

    public subscript<Value: FixedWidthInteger>(_ field: KeyPath<vm_statistics64, Value>) -> Value? {
        MemoryLayout<vm_statistics64>.offset(of: field).flatMap { offset in offset + MemoryLayout<Value>.size <= statisticsSize ? statistics[keyPath: field] : nil }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var container = encoder.container(keyedBy: CodingKeys.self)
        var pages = container.nestedContainer(keyedBy: StringCodingKey.self, forKey: .vmStatistics)
        try Self.fields32.forEach { name, field in try pages.encodeIfPresent(self[field], forKey: name) }
        try Self.fields64.forEach { name, field in try pages.encodeIfPresent(self[field], forKey: name) }
        var swap = container.nestedContainer(keyedBy: StringCodingKey.self, forKey: .swapUsage)
        try swap.encode(swapUsage.xsu_total, forKey: "xsu_total")
        try swap.encode(swapUsage.xsu_avail, forKey: "xsu_avail")
        try swap.encode(swapUsage.xsu_used, forKey: "xsu_used")
        try swap.encode(swapUsage.xsu_pagesize, forKey: "xsu_pagesize")
        try swap.encode(swapUsage.xsu_encrypted, forKey: "xsu_encrypted")
        try container.encodeIfPresent(memoryFreePercentage, forKey: .memoryFreePercentage)
        try container.encode(loadAverage, forKey: .loadAverage)
    }
}

extension SystemLoad {
    public init() throws(HostError) {
        let (processors, (vmStatistics, size)) = try Self.withHost { host throws(HostError) in
            try (Self.processorTicks(on: host), Self.statistics(on: host, flavor: HOST_VM_INFO64, as: vm_statistics64.self, for: .vmStatistics, prefixes: Self.revisions))
        }
        try self.init(
            processors: processors, vmStatistics: vmStatistics, statisticsSize: size, swapUsage: Sysctl("vm.swapusage").value(),
            memoryFreePercentage: Result { () throws(HostError) in try Int(Sysctl("kern.memorystatus_level").value(as: UInt32.self)) },
            loadAverage: Self.loadAverage { averages in unsafe getloadavg(&averages, Int32(SIMD3<Double>.scalarCount)) })
    }

    static func loadAverage(_ read: (inout [Double]) -> Int32) throws(HostError) -> SIMD3<Double> {
        var averages = [Double](repeating: 0, count: SIMD3<Double>.scalarCount)
        let filled = try HostError.catching(fileCall { read(&averages) }) { code in .system(.systemLoad, code) }
        try HostQuery.systemLoad.check(size: Int(filled), expected: averages.count)
        return SIMD3(averages)
    }

    private static func withHost<Value>(_ read: (host_t) throws(HostError) -> Value) throws(HostError) -> Value {
        try Mach.Port<Mach.SendRight>(name: mach_host_self()).withBorrowedName { host in Result { () throws(HostError) in try read(host) } }.get()
    }

    private static func processorTicks(on host: host_t) throws(HostError) -> [SIMD4<UInt32>] {
        let query = HostQuery.systemLoad
        var (count, words) = (natural_t(), mach_msg_type_number_t())
        var loads: processor_info_array_t?
        try query.check(unsafe host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &count, &loads, &words))
        let ticks = try unsafe query.require(loads)
        let bytes = Int(words) * MemoryLayout<integer_t>.stride
        return try HostError.withCleanup { () throws(HostError) in
            try query.check(size: Int(words), expected: Int(count) * Int(CPU_STATE_MAX))
            return unsafe UnsafeRawBufferPointer(start: ticks, count: bytes).withMemoryRebound(to: processor_cpu_load_info.self) { cpus in
                unsafe cpus.map { cpu in SIMD4(cpu.cpu_ticks.0, cpu.cpu_ticks.1, cpu.cpu_ticks.2, cpu.cpu_ticks.3) }
            }
        } cleanup: { () throws(HostError) in
            try query.check(unsafe vm_deallocate(mach_task_self_, vm_address_t(bitPattern: ticks), vm_size_t(bytes)))
        }
    }

    private static let revisions: [Int] = {
        let fields: [KeyPath<vm_statistics64, UInt64>] = [\.decompressions, \.swapped_count, \.total_tag_storage_pages, \.speculative_pages_created, \.swap_count, \.executable_count]
        return fields.compactMap { MemoryLayout<vm_statistics64>.offset(of: $0) }
    }()

    private static func statistics<Record: BitwiseCopyable>(
        on host: host_t, flavor: host_flavor_t, as _: Record.Type, for query: HostQuery, prefixes: [Int] = []
    ) throws(HostError) -> (record: Record, size: Int) {
        let stride = MemoryLayout<integer_t>.stride
        let capacity = MemoryLayout<Record>.size / stride
        var filled = mach_msg_type_number_t(capacity)
        let statistics: Record = try unsafe readKernel { buffer throws(HostError) in
            try query.check(unsafe buffer.withMemoryRebound(to: integer_t.self) { words in unsafe host_statistics64(host, flavor, words.baseAddress, &filled) })
        }
        let size = Int(filled) * stride
        try HostError.require(size == MemoryLayout<Record>.size || prefixes.contains(size), .size(query, expected: capacity, read: Int(filled)))
        return (statistics, size)
    }
}
