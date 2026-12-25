internal import CasePathsCore
internal import Darwin
internal import Encoding
internal import Files
public import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

extension ProcessInfo {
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
    fileprivate init(level: UInt32) throws(HostError) {
        func count(_ field: String) throws(HostError) -> Int { try Int(Sysctl("hw.perflevel\(level).\(field)").value(as: Int32.self)) }
        func cache(_ field: String) throws(HostError) -> Int? {
            do throws(HostError) { return try count(field) } catch where [.invalidArgument, .noSuchFileOrDirectory].contains(error[case: \.system]?.1) { return nil }
        }
        try self.init(
            name: Sysctl("hw.perflevel\(level).name").string(), physicalCPU: count("physicalcpu"), physicalCPUMax: count("physicalcpu_max"), logicalCPU: count("logicalcpu"),
            logicalCPUMax: count("logicalcpu_max"), l1ICacheSize: cache("l1icachesize"), l1DCacheSize: cache("l1dcachesize"), l2CacheSize: cache("l2cachesize"), l3CacheSize: cache("l3cachesize"),
            cpusPerL2: cache("cpusperl2"), cpusPerL3: cache("cpusperl3"))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInfo {

    // --- [HARDWARE]

    public var modelIdentifier: String { get throws(HostError) { try Sysctl("hw.product").string() } }

    public var architecture: String { get throws(HostError) { try Sysctl("hw.machine").string() } }

    public var isVirtualMachine: Bool { get throws(HostError) { try Sysctl("kern.hv_vmm_present").value(as: Int32.self) != 0 } }

    public var performanceLevels: [PerformanceLevel] { get throws(HostError) { try (0..<Sysctl("hw.nperflevels").value(as: UInt32.self)).map(PerformanceLevel.init(level:)) } }

    public var hardwareUUID: UUID {
        get throws(HostError) {
            var host: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            var wait = timespec()
            _ = try HostError.catching(fileCall { withUnsafeMutableBytes(of: &host) { buffer in unsafe gethostuuid(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), &wait) } }) { code in
                .system(.hostUUID, code)
            }
            return UUID(uuid: host)
        }
    }

    public var isClamshellClosed: Bool? {
        let root = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { _ = IOObjectRelease(root) }
        return unsafe IORegistryEntryCreateCFProperty(root, kAppleClamshellStateKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
    }

    // --- [SYSTEM]

    public var nodeName: String { get throws(HostError) { try Sysctl("kern.hostname").string() } }

    public var operatingSystemProductVersion: String { get throws(HostError) { try Sysctl("kern.osproductversion").string() } }

    public var operatingSystemBuild: String { get throws(HostError) { try Sysctl("kern.osversion").string() } }

    public var bootSessionUUID: UUID {
        get throws(HostError) {
            let text = try Sysctl("kern.bootsessionuuid").string()
            return switch UUID(uuidString: text) {
            case let session?: session
            case nil: throw .unrecognized(.sysctl("kern.bootsessionuuid"), text)
            }
        }
    }
}
