internal import CasePathsCore
internal import Darwin
internal import Encoding
internal import Files
public import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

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
    init(level: UInt32) throws(HostError) {
        func count(_ field: String) throws(HostError) -> Int { try Int(Sysctl("hw.perflevel\(level).\(field)").value(as: Int32.self)) }
        func cache(_ field: String) throws(HostError) -> Int? {
            do throws(HostError) { return try count(field) } catch where [.invalidArgument, .noSuchFileOrDirectory].contains(error.reason[case: \.system]?.1) { return nil }
        }
        try self.init(
            name: Sysctl("hw.perflevel\(level).name").string(), physicalCPU: count("physicalcpu"), physicalCPUMax: count("physicalcpu_max"), logicalCPU: count("logicalcpu"),
            logicalCPUMax: count("logicalcpu_max"), l1ICacheSize: cache("l1icachesize"), l1DCacheSize: cache("l1dcachesize"), l2CacheSize: cache("l2cachesize"), l3CacheSize: cache("l3cachesize"),
            cpusPerL2: cache("cpusperl2"), cpusPerL3: cache("cpusperl3"))
    }
}

extension HostInfo {
    public init() {
        self.init(
            platformUUID: Result(catching: Self.platformUUID), product: Result(catching: Self.product), machine: Result(catching: Self.machine), productVersion: Result(catching: Self.productVersion),
            buildVersion: Result(catching: Self.buildVersion), bootSessionUUID: Result(catching: Self.bootSessionUUID), hvVMMPresent: Result(catching: Self.isVMMPresent),
            performanceLevels: Result(catching: Self.performanceLevels))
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

    public static func platformUUID() throws(HostError) -> UUID {
        var host: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var wait = timespec()
        _ = try HostError.catching(as: HostError.system(.hostUUID)) { () throws(Errno) in
            try fileCall { withUnsafeMutableBytes(of: &host) { buffer in unsafe gethostuuid(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), &wait) } }
        }
        return UUID(uuid: host)
    }

    public static func product() throws(HostError) -> String { try Sysctl("hw.product").string() }

    public static func machine() throws(HostError) -> String { try Sysctl("hw.machine").string() }

    public static func productVersion() throws(HostError) -> String { try Sysctl("kern.osproductversion").string() }

    public static func buildVersion() throws(HostError) -> String { try Sysctl("kern.osversion").string() }

    public static func bootSessionUUID() throws(HostError) -> UUID {
        let text = try Sysctl("kern.bootsessionuuid").string()
        return switch UUID(uuidString: text) {
        case let session?: session
        case nil: throw .init(.unrecognized(.sysctl("kern.bootsessionuuid"), text))
        }
    }

    public static func isVMMPresent() throws(HostError) -> Bool { try Sysctl("kern.hv_vmm_present").value(as: Int32.self) != 0 }

    public static func performanceLevels() throws(HostError) -> [PerformanceLevel] { try (0..<Sysctl("hw.nperflevels").value(as: UInt32.self)).map(PerformanceLevel.init(level:)) }
}
