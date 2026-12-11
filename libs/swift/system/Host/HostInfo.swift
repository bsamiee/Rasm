internal import Darwin
package import Errors
package import Foundation
internal import IOKit
internal import IOKit.pwr_mgt
internal import System

// --- [MODELS] --------------------------------------------------------------------------

public struct HostInfo: Sendable {
    package struct PerformanceLevel: Sendable {
        package let name: String
        package let physicalCPU: Int
        package let physicalCPUMax: Int
        package let logicalCPU: Int
        package let logicalCPUMax: Int
        package let l1ICacheSize: Int?
        package let l1DCacheSize: Int?
        package let l2CacheSize: Int?
        package let l3CacheSize: Int?
        package let cpusPerL2: Int?
        package let cpusPerL3: Int?
    }

    package let platformUUID: Result<UUID, DomainError<HostReason>>
    package let product: Result<String, DomainError<HostReason>>
    package let machine: Result<String, DomainError<HostReason>>
    package let productVersion: Result<String, DomainError<HostReason>>
    package let buildVersion: Result<String, DomainError<HostReason>>
    package let bootSessionUUID: Result<UUID, DomainError<HostReason>>
    package let hvVMMPresent: Result<Bool, DomainError<HostReason>>
    package let performanceLevels: Result<[PerformanceLevel], DomainError<HostReason>>
}

extension HostInfo.PerformanceLevel {
    init(level: Int32) throws(DomainError<HostReason>) {
        func count(_ field: String) throws(DomainError<HostReason>) -> Int { try Int(Sysctl.value("hw.perflevel\(level).\(field)", as: Int32.self)) }
        func cache(_ field: String) throws(DomainError<HostReason>) -> Int? {
            do throws(DomainError<HostReason>) {
                return try count(field)
            } catch  where error.reason == .system(.invalidArgument) || error.reason == .system(.noSuchFileOrDirectory) {
                return nil
            }
        }
        try self.init(
            name: Sysctl.string("hw.perflevel\(level).name"),
            physicalCPU: count("physicalcpu"),
            physicalCPUMax: count("physicalcpu_max"),
            logicalCPU: count("logicalcpu"),
            logicalCPUMax: count("logicalcpu_max"),
            l1ICacheSize: cache("l1icachesize"),
            l1DCacheSize: cache("l1dcachesize"),
            l2CacheSize: cache("l2cachesize"),
            l3CacheSize: cache("l3cachesize"),
            cpusPerL2: cache("cpusperl2"),
            cpusPerL3: cache("cpusperl3"),
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HostInfo {
    package init() {
        self.init(
            platformUUID: Result { () throws(DomainError<HostReason>) in try Self.platformUUID() },
            product: Result { () throws(DomainError<HostReason>) in try Self.product() },
            machine: Result { () throws(DomainError<HostReason>) in try Self.machine() },
            productVersion: Result { () throws(DomainError<HostReason>) in try Self.productVersion() },
            buildVersion: Result { () throws(DomainError<HostReason>) in try Self.buildVersion() },
            bootSessionUUID: Result { () throws(DomainError<HostReason>) in try Self.bootSessionUUID() },
            hvVMMPresent: Result { () throws(DomainError<HostReason>) in try Self.isVMMPresent() },
            performanceLevels: Result { () throws(DomainError<HostReason>) in try Self.performanceLevels() },
        )
    }

    package static func platformUUID() throws(DomainError<HostReason>) -> UUID {
        var host: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var wait = timespec()
        let status: Int32 = withUnsafeMutableBytes(of: &host) { buffer in
            unsafe gethostuuid(buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), &wait)
        }
        guard status == 0 else { throw DomainError<HostReason>(subject: "gethostuuid", reason: .system(Errno(rawValue: errno))) }
        return UUID(uuid: host)
    }

    package static func product() throws(DomainError<HostReason>) -> String {
        try Sysctl.string([CTL_HW, HW_PRODUCT])
    }

    package static func machine() throws(DomainError<HostReason>) -> String {
        var system = utsname()
        guard unsafe uname(&system) == 0 else { throw DomainError<HostReason>(subject: "uname", reason: .system(Errno(rawValue: errno))) }
        return withUnsafeBytes(of: system.machine) { bytes in unsafe String(decoding: bytes.prefix { unit in unit != 0 }, as: UTF8.self) }
    }

    package static func productVersion() throws(DomainError<HostReason>) -> String {
        try Sysctl.string("kern.osproductversion")
    }

    package static func buildVersion() throws(DomainError<HostReason>) -> String {
        try Sysctl.string([CTL_KERN, KERN_OSVERSION])
    }

    package static func bootSessionUUID() throws(DomainError<HostReason>) -> UUID {
        let text: String = try Sysctl.string("kern.bootsessionuuid")
        guard let session = UUID(uuidString: text) else { throw DomainError<HostReason>(subject: "kern.bootsessionuuid", reason: .malformed(text)) }
        return session
    }

    package static func isVMMPresent() throws(DomainError<HostReason>) -> Bool {
        try Sysctl.value("kern.hv_vmm_present", as: Int32.self) != 0
    }

    package static func performanceLevels() throws(DomainError<HostReason>) -> [PerformanceLevel] {
        try (0..<Sysctl.value("hw.nperflevels", as: Int32.self)).map { (level: Int32) throws(DomainError<HostReason>) -> PerformanceLevel in
            try PerformanceLevel(level: level)
        }
    }

    public static var isClamshellClosed: Bool {
        let root = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return false }
        defer { _ = IOObjectRelease(root) }
        return (unsafe IORegistryEntryCreateCFProperty(root, kAppleClamshellStateKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool) ?? false
    }
}
