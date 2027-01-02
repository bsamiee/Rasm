internal import Concurrency
internal import Darwin
internal import Encoding
internal import Files
public import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
internal import Processes
internal import System
internal import SystemConfiguration

// --- [TYPES] ---------------------------------------------------------------------------

extension ProcessInfo {
    public struct Hardware: Sendable {
        public private(set) var code: String?
        public private(set) var model: String?
        public private(set) var chip: String?
        public private(set) var system: String?
        public private(set) var startupDisk: String?
        public private(set) var serialNumber: String?
        public private(set) var memory: UInt64?

        public init() {}

        @concurrent public static func current() async -> (facts: Self, title: String?, failures: [any Error]) {
            let process = ProcessInfo.processInfo
            var failures: [any Error] = []
            func read(_ operation: () throws(any Error) -> String?) -> String? {
                do { return try operation() } catch {
                    failures.append(error)
                    return nil
                }
            }
            var facts = Self()
            facts.code = read { try process.modelIdentifier }
            facts.model = read { try process.marketingModelName } ?? facts.code
            facts.chip = read { try process.chipBrand }
            facts.system = read { try process.operatingSystemProductVersion }
            facts.serialNumber = read { try process.serialNumber }
            facts.memory = process.physicalMemory
            facts.startupDisk = read {
                let system = try FileManager.default.url(for: .libraryDirectory, in: .systemDomainMask, appropriateFor: nil, create: false)
                return try system.resourceValues(forKeys: [.volumeNameKey]).volumeName
            }
            let title = read { try process.computerName } ?? facts.model ?? read { try process.nodeName }
            return (facts, title, failures)
        }
    }

    public struct Clamshell: Equatable, Sendable {
        fileprivate static let service = "IOPMrootDomain"

        public let isClosed: Bool?
        public let causesSleep: Bool?
        public let issues: [HostError]

        fileprivate static func read(_ entry: RegistryEntry?) throws(HostError) -> Self? {
            let query = HostQuery.registry(service)
            return try reading(query.require(entry).properties(for: query))
        }

        static func reading(_ properties: [String: Any]) -> Self? {
            var fields = HostQuery.Fields(values: properties, query: HostQuery.registry)
            let closed: Bool? = fields.read(kAppleClamshellStateKey)
            let sleeps: Bool? = fields.read(kAppleClamshellCausesSleepKey)
            return closed == nil && sleeps == nil && fields.issues.isEmpty ? nil : Self(isClosed: closed, causesSleep: sleeps, issues: fields.issues)
        }
    }

    public struct PerformanceLevel: Hashable, Sendable {
        public let name: String
        public let physicalCPU: Int
        public let physicalCPUMax: Int
        public let logicalCPU: Int
        public let logicalCPUMax: Int
        public let l1ICacheSize: Int?
        public let l1DCacheSize: Int?
        public let l2CacheSize: Int?
        public let l3CacheSize: Int?
        public let cpusPerL2: Int?
        public let cpusPerL3: Int?
    }
}

extension ProcessInfo.PerformanceLevel {
    init(level: Int32, from sysctl: (String) -> Sysctl) throws(HostError) {
        func count(_ field: String) throws(HostError) -> Int { try Int(sysctl("hw.perflevel\(level).\(field)").count()) }
        func cache(_ field: String) throws(HostError) -> Int? { do throws(HostError) { return try count(field) } catch .system(_, .noSuchFileOrDirectory), .system(_, .invalidArgument) { return nil } }
        try self.init(
            name: sysctl("hw.perflevel\(level).name").string(), physicalCPU: count("physicalcpu"), physicalCPUMax: count("physicalcpu_max"), logicalCPU: count("logicalcpu"),
            logicalCPUMax: count("logicalcpu_max"), l1ICacheSize: cache("l1icachesize"), l1DCacheSize: cache("l1dcachesize"), l2CacheSize: cache("l2cachesize"), l3CacheSize: cache("l3cachesize"),
            cpusPerL2: cache("cpusperl2"), cpusPerL3: cache("cpusperl3"))
    }

    static func all(from sysctl: (String) -> Sysctl) throws(HostError) -> [Self] { try (0..<sysctl("hw.nperflevels").count()).map { level throws(HostError) in try Self(level: level, from: sysctl) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInfo {

    // --- [HARDWARE] ------------------------------------------------------------------------

    public var modelIdentifier: String { get throws(HostError) { try Sysctl("hw.product").string() } }
    public var architecture: String { get throws(HostError) { try Sysctl("hw.machine").string() } }
    public var chipBrand: String { get throws(HostError) { try Sysctl("machdep.cpu.brand_string").string() } }
    public var isVirtualMachine: Bool { get throws(HostError) { try Sysctl("kern.hv_vmm_present").value(as: Int32.self) != 0 } }
    public var performanceLevels: [PerformanceLevel] { get throws(HostError) { try PerformanceLevel.all { name in Sysctl(name) } } }

    public var marketingModelName: String? {
        get throws(HostError) {
            let key = "product-name"
            let query = HostQuery.registry(key)
            return try (RegistryEntry(path: "\(kIODeviceTreePlane):/product")?[key]).flatMap { value throws(HostError) in
                let data: Data = try query.decode(value)
                let name = try HostError.require(String(validating: data.prefix { $0 != 0 }, as: UTF8.self), or: .foundation(query, CocoaError(.fileReadInapplicableStringEncoding) as NSError))
                return name.isEmpty ? nil : name
            }
        }
    }

    public var serialNumber: String {
        get throws(HostError) {
            let query = HostQuery.registry(kIOPlatformSerialNumberKey)
            let text: String = try query.decode(RegistryEntry(matching: "IOPlatformExpertDevice")?[kIOPlatformSerialNumberKey])
            return try query.require(text.isEmpty ? nil : text)
        }
    }

    public var clamshell: Clamshell? { get throws(HostError) { try Clamshell.read(RegistryEntry(matching: Clamshell.service)) } }
    public var isClamshellClosed: Bool? { get throws(HostError) { try clamshellValue(kAppleClamshellStateKey) } }
    public var isClamshellSleepEnabled: Bool? { get throws(HostError) { try clamshellValue(kAppleClamshellCausesSleepKey) } }

    private func clamshellValue(_ key: String) throws(HostError) -> Bool? {
        let query = HostQuery.registry(key)
        return try query.require(RegistryEntry(matching: Clamshell.service))[key].map { value throws(HostError) in try query.decode(value) }
    }

    public var hardwareUUID: UUID { get throws(HostError) { try hostUUID(waiting: nil) } }

    public func hardwareUUID(waiting limit: Duration) throws(HostError) -> UUID { try hostUUID(waiting: limit) }

    func hostUUID(
        waiting limit: Duration?,
        query: (inout timespec) throws(Errno) -> uuid_t = { wait throws(Errno) in
            try unsafe readKernel { buffer throws(Errno) in _ = try fileCall { unsafe gethostuuid(buffer.bindMemory(to: UInt8.self).baseAddress, &wait) } }
        }
    ) throws(HostError) -> UUID {
        var wait =
            try limit.map { limit throws(HostError) -> timespec in
                let nanoseconds = Int(limit.components.attoseconds / 1_000_000_000)
                let seconds = limit.components.seconds > 0 || nanoseconds > 0 ? UInt32(exactly: limit.components.seconds) : nil
                return timespec(tv_sec: Int(try HostError.require(seconds, or: .outOfRange(.hostUUID, limit / .seconds(1)))), tv_nsec: nanoseconds)
            } ?? timespec()
        return UUID(uuid: try HostError.catching(query(&wait)) { code in .system(.hostUUID, code) })
    }

    // --- [SYSTEM] --------------------------------------------------------------------------

    public var computerName: String? {
        get throws(HostError) {
            switch SCDynamicStoreCopyComputerName(nil, nil) {
            case let name?: return name as String
            case nil:
                switch Int(SCError()) {
                case kSCStatusOK, kSCStatusNoKey: return nil
                default:
                    let cause: any Error = SCCopyLastError()
                    throw .foundation(.registry(kSCPropSystemComputerName as String), cause as NSError)
                }
            }
        }
    }

    public var nodeName: String { get throws(HostError) { try Sysctl("kern.hostname").string() } }
    public var operatingSystemProductVersion: String { get throws(HostError) { try Sysctl("kern.osproductversion").string() } }
    public var operatingSystemBuild: String { get throws(HostError) { try Sysctl("kern.osversion").string() } }

    public var bootSessionUUID: UUID {
        get throws(HostError) {
            let query = Sysctl("kern.bootsessionuuid")
            let text = try query.string()
            return try HostError.require(UUID(uuidString: text), or: .unrecognized(.sysctl(query.name), text))
        }
    }

    // --- [OBSERVATION] ---------------------------------------------------------------------

    public func clamshellChanges() -> some AsyncSequence<Result<Clamshell?, HostError>, Never> & Sendable { RegistryEntry.changes(matching: Clamshell.service, Clamshell.read) }

    public func lowPowerModeChanges() -> some AsyncSequence<Bool, Never> & Sendable {
        PerIterator(iterator: { NotificationCenter.default.signals(of: self, for: .powerStateDidChange).readings { self.isLowPowerModeEnabled }.makeAsyncIterator() })
    }

    public func thermalStateChanges() -> some AsyncSequence<ThermalState, Never> & Sendable {
        PerIterator(iterator: {
            _ = self.thermalState
            return NotificationCenter.default.signals(of: self, for: .thermalStateDidChange).readings { self.thermalState }.makeAsyncIterator()
        })
    }

    // --- [ACTIVITY] ------------------------------------------------------------------------

    public func withActivity<Value: ~Copyable, Failure: Error>(options: ActivityOptions, reason: String, _ body: () async throws(Failure) -> Value) async throws(Failure) -> Value {
        try await withActivity(options: options, reason: reason, begin: beginActivity(options:reason:), end: endActivity(_:), body)
    }

    func withActivity<Value: ~Copyable, Failure: Error>(
        options: ActivityOptions, reason: String, begin: (ActivityOptions, String) -> any NSObjectProtocol, end: (any NSObjectProtocol) -> Void, _ body: () async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let token = begin(options, reason)
        defer { end(token) }
        return try await body()
    }
}
