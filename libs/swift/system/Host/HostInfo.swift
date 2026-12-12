internal import Darwin
public import Encoding
public import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
internal import System

// --- [MODELS] --------------------------------------------------------------------------

public struct HostInfo: Sendable {
    public struct PerformanceLevel: Sendable {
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

    public let platformUUID: Result<UUID, DomainError<HostReason>>
    public let product: Result<String, DomainError<HostReason>>
    public let machine: Result<String, DomainError<HostReason>>
    public let productVersion: Result<String, DomainError<HostReason>>
    public let buildVersion: Result<String, DomainError<HostReason>>
    public let bootSessionUUID: Result<UUID, DomainError<HostReason>>
    public let hvVMMPresent: Result<Bool, DomainError<HostReason>>
    public let performanceLevels: Result<[PerformanceLevel], DomainError<HostReason>>
}

extension HostInfo.PerformanceLevel {
    init(level: Int32) throws(DomainError<HostReason>) {
        let prefix = "hw.perflevel\(level)."
        func count(_ field: String) throws(DomainError<HostReason>) -> Int { try Int(Sysctl.value(prefix + field, as: Int32.self)) }
        func cache(_ field: String) throws(DomainError<HostReason>) -> Int? {
            do throws(DomainError<HostReason>) { return try count(field) } catch  where error.reason == .system(.invalidArgument) || error.reason == .system(.noSuchFileOrDirectory) { return nil }
        }
        try self.init(
            name: Sysctl.string("hw.perflevel\(level).name"), physicalCPU: count("physicalcpu"), physicalCPUMax: count("physicalcpu_max"), logicalCPU: count("logicalcpu"),
            logicalCPUMax: count("logicalcpu_max"), l1ICacheSize: cache("l1icachesize"), l1DCacheSize: cache("l1dcachesize"), l2CacheSize: cache("l2cachesize"), l3CacheSize: cache("l3cachesize"),
            cpusPerL2: cache("cpusperl2"), cpusPerL3: cache("cpusperl3"))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HostInfo {
    public init() {
        self.init(
            platformUUID: Result { () throws(DomainError<HostReason>) in try Self.platformUUID() }, product: Result { () throws(DomainError<HostReason>) in try Self.product() },
            machine: Result { () throws(DomainError<HostReason>) in try Self.machine() }, productVersion: Result { () throws(DomainError<HostReason>) in try Self.productVersion() },
            buildVersion: Result { () throws(DomainError<HostReason>) in try Self.buildVersion() }, bootSessionUUID: Result { () throws(DomainError<HostReason>) in try Self.bootSessionUUID() },
            hvVMMPresent: Result { () throws(DomainError<HostReason>) in try Self.isVMMPresent() }, performanceLevels: Result { () throws(DomainError<HostReason>) in try Self.performanceLevels() })
    }

    public static func platformUUID() throws(DomainError<HostReason>) -> UUID {
        var host: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var wait = timespec()
        let status: Int32 = withUnsafeMutableBytes(of: &host) { buffer in unsafe gethostuuid(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), &wait) }
        return switch status {
        case 0: UUID(uuid: host)
        default: throw DomainError<HostReason>(subject: "gethostuuid", reason: .system(Errno(rawValue: errno)))
        }
    }

    public static func product() throws(DomainError<HostReason>) -> String { try Sysctl.string([CTL_HW, HW_PRODUCT]) }

    public static func machine() throws(DomainError<HostReason>) -> String {
        var system = utsname()
        return switch unsafe uname(&system) {
        case 0: withUnsafeBytes(of: system.machine) { bytes in unsafe String(decoding: bytes.prefix { unit in unit != 0 }, as: UTF8.self) }
        default: throw DomainError<HostReason>(subject: "uname", reason: .system(Errno(rawValue: errno)))
        }
    }

    public static func productVersion() throws(DomainError<HostReason>) -> String { try Sysctl.string("kern.osproductversion") }

    public static func buildVersion() throws(DomainError<HostReason>) -> String { try Sysctl.string([CTL_KERN, KERN_OSVERSION]) }

    public static func bootSessionUUID() throws(DomainError<HostReason>) -> UUID {
        let text: String = try Sysctl.string("kern.bootsessionuuid")
        return switch UUID(uuidString: text) {
        case let session?: session
        case nil: throw DomainError<HostReason>(subject: "kern.bootsessionuuid", reason: .malformed(text))
        }
    }

    public static func isVMMPresent() throws(DomainError<HostReason>) -> Bool { try Sysctl.value("kern.hv_vmm_present", as: Int32.self) != 0 }

    public static func performanceLevels() throws(DomainError<HostReason>) -> [PerformanceLevel] {
        let count: Int32 = try Sysctl.value("hw.nperflevels")
        switch count {
        case 0...: return try (0..<count).map(PerformanceLevel.init(level:))
        default: throw .init(subject: "hw.nperflevels", reason: .malformed(String(count)))
        }
    }

    public static var isClamshellClosed: Bool? {
        let root = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        switch root {
        case IO_OBJECT_NULL: return nil
        default:
            defer { _ = IOObjectRelease(root) }
            return (unsafe IORegistryEntryCreateCFProperty(root, kAppleClamshellStateKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool)
        }
    }
}
