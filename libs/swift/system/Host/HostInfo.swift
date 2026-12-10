import Darwin
package import Foundation
import IOKit
import IOKit.pwr_mgt
import System

// --- [MODELS] --------------------------------------------------------------------------

package struct HostInfo: Sendable {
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

    package let platformUUID: Result<UUID, HostError>
    package let product: Result<String, HostError>
    package let machine: Result<String, HostError>
    package let productVersion: Result<String, HostError>
    package let buildVersion: Result<String, HostError>
    package let bootSessionUUID: Result<UUID, HostError>
    package let hvVMMPresent: Result<Bool, HostError>
    package let performanceLevels: Result<[PerformanceLevel], HostError>
}

extension HostInfo.PerformanceLevel {
    init(level: Int32) throws(HostError) {
        func count(_ field: String) throws(HostError) -> Int { try Int(Sysctl.value("hw.perflevel\(level).\(field)", Int32())) }
        func cache(_ field: String) throws(HostError) -> Int? {
            do throws(HostError) {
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

extension HostInfo {
    package init() {
        self.init(
            platformUUID: Result { () throws(HostError) -> UUID in
                var host: [UInt8] = Array(repeating: 0, count: MemoryLayout<uuid_t>.size)
                var wait = timespec()
                guard unsafe gethostuuid(&host, &wait) == 0 else { throw HostError(subject: "gethostuuid", reason: .system(Errno(rawValue: errno))) }
                return host.withUnsafeBytes { bytes in unsafe UUID(uuid: bytes.loadUnaligned(as: uuid_t.self)) }
            },
            product: Result { () throws(HostError) -> String in try Sysctl.string([CTL_HW, HW_PRODUCT]) },
            machine: Result { () throws(HostError) -> String in
                var system = utsname()
                guard unsafe uname(&system) == 0 else { throw HostError(subject: "uname", reason: .system(Errno(rawValue: errno))) }
                return withUnsafeBytes(of: system.machine) { bytes in unsafe String(decoding: bytes.prefix { unit in unit != 0 }, as: UTF8.self) }
            },
            productVersion: Result { () throws(HostError) -> String in try Sysctl.string("kern.osproductversion") },
            buildVersion: Result { () throws(HostError) -> String in try Sysctl.string([CTL_KERN, KERN_OSVERSION]) },
            bootSessionUUID: Result { () throws(HostError) -> UUID in
                let text: String = try Sysctl.string("kern.bootsessionuuid")
                guard let session = UUID(uuidString: text) else { throw HostError(subject: "kern.bootsessionuuid", reason: .malformed(text)) }
                return session
            },
            hvVMMPresent: Result { () throws(HostError) -> Bool in try Sysctl.value("kern.hv_vmm_present", Int32()) != 0 },
            performanceLevels: Result { () throws(HostError) -> [PerformanceLevel] in
                try (0..<Sysctl.value("hw.nperflevels", Int32())).map { (level: Int32) throws(HostError) -> PerformanceLevel in try PerformanceLevel(level: level) }
            },
        )
    }

    package static var isClamshellClosed: Bool {
        let root = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return false }
        defer { _ = IOObjectRelease(root) }
        return (unsafe IORegistryEntryCreateCFProperty(root, kAppleClamshellStateKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool) ?? false
    }
}
