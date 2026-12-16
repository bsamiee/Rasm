internal import CasePathsCore
internal import Darwin
internal import Encoding
internal import Files
public import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
internal import System

// --- [MODELS] --------------------------------------------------------------------------

public struct HostInfo: Sendable {
    public struct PerformanceLevel: Equatable, Hashable, Sendable {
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

    public let platformUUID: Result<UUID, HostError>
    public let product: Result<String, HostError>
    public let machine: Result<String, HostError>
    public let productVersion: Result<String, HostError>
    public let buildVersion: Result<String, HostError>
    public let bootSessionUUID: Result<UUID, HostError>
    public let hvVMMPresent: Result<Bool, HostError>
    public let performanceLevels: Result<[PerformanceLevel], HostError>
}

extension HostInfo.PerformanceLevel {
    init(level: Int32) throws(HostError) {
        let prefix = "hw.perflevel\(level)."
        func count(_ field: String) throws(HostError) -> Int { try Int(Sysctl.value(prefix + field, as: Int32.self)) }
        func cache(_ field: String) throws(HostError) -> Int? {
            do throws(HostError) { return try count(field) } catch where error.reason[case: \.system].map({ failure in [Errno.invalidArgument, .noSuchFileOrDirectory].contains(failure.1) }) == true {
                return nil
            }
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
            platformUUID: Result { () throws(HostError) in try Self.platformUUID() }, product: Result { () throws(HostError) in try Self.product() },
            machine: Result { () throws(HostError) in try Self.machine() }, productVersion: Result { () throws(HostError) in try Self.productVersion() },
            buildVersion: Result { () throws(HostError) in try Self.buildVersion() }, bootSessionUUID: Result { () throws(HostError) in try Self.bootSessionUUID() },
            hvVMMPresent: Result { () throws(HostError) in try Self.isVMMPresent() }, performanceLevels: Result { () throws(HostError) in try Self.performanceLevels() })
    }

    public static func platformUUID() throws(HostError) -> UUID {
        var host: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var wait = timespec()
        _ = try HostError.catching(as: { code in .system(.hostUUID, code) }) { () throws(Errno) in
            try fileCall { withUnsafeMutableBytes(of: &host) { buffer in unsafe gethostuuid(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), &wait) } }
        }
        return UUID(uuid: host)
    }

    public static func product() throws(HostError) -> String { try Sysctl.string([CTL_HW, HW_PRODUCT]) }

    public static func machine() throws(HostError) -> String {
        var system = utsname()
        _ = try HostError.catching(as: { code in .system(.uname, code) }) { () throws(Errno) in try fileCall { unsafe uname(&system) } }
        return withUnsafeBytes(of: system.machine) { bytes in unsafe String(decoding: bytes.prefix { unit in unit != 0 }, as: UTF8.self) }
    }

    public static func productVersion() throws(HostError) -> String { try Sysctl.string("kern.osproductversion") }

    public static func buildVersion() throws(HostError) -> String { try Sysctl.string([CTL_KERN, KERN_OSVERSION]) }

    public static func bootSessionUUID() throws(HostError) -> UUID {
        let text: String = try Sysctl.string("kern.bootsessionuuid")
        return switch UUID(uuidString: text) {
        case let session?: session
        case nil: throw HostError(.unrecognized(.sysctl("kern.bootsessionuuid"), text))
        }
    }

    public static func isVMMPresent() throws(HostError) -> Bool { try Sysctl.value("kern.hv_vmm_present", as: Int32.self) != 0 }

    public static func performanceLevels() throws(HostError) -> [PerformanceLevel] {
        let count: Int32 = try Sysctl.value("hw.nperflevels")
        switch count {
        case 0...: return try (0..<count).map(PerformanceLevel.init(level:))
        default: throw .init(.outOfRange(.sysctl("hw.nperflevels"), Double(count)))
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
