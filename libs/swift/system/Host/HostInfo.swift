import Darwin
package import Foundation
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

    package let platformUUID: Result<UUID, HostFailure>
    package let product: Result<String, HostFailure>
    package let machine: Result<String, HostFailure>
    package let productVersion: Result<String, HostFailure>
    package let buildVersion: Result<String, HostFailure>
    package let bootSessionUUID: Result<UUID, HostFailure>
    package let hvVMMPresent: Result<Bool, HostFailure>
    package let performanceLevels: Result<[PerformanceLevel], HostFailure>
}

extension HostInfo.PerformanceLevel {
    init(level: Int32) throws(HostFailure) {
        func count(_ field: String) throws(HostFailure) -> Int { try Int(Sysctl.value("hw.perflevel\(level).\(field)", Int32())) }
        func cache(_ field: String) throws(HostFailure) -> Int? {
            do throws(HostFailure) {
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
            platformUUID: Result { () throws(HostFailure) -> UUID in
                var host: [UInt8] = Array(repeating: 0, count: MemoryLayout<uuid_t>.size)
                var wait = timespec()
                guard unsafe gethostuuid(&host, &wait) == 0 else { throw HostFailure(subject: "gethostuuid", reason: .system(Errno(rawValue: errno))) }
                return host.withUnsafeBytes { bytes in unsafe UUID(uuid: bytes.loadUnaligned(as: uuid_t.self)) }
            },
            product: Result { () throws(HostFailure) -> String in try Sysctl.string([CTL_HW, HW_PRODUCT]) },
            machine: Result { () throws(HostFailure) -> String in
                var system = utsname()
                guard unsafe uname(&system) == 0 else { throw HostFailure(subject: "uname", reason: .system(Errno(rawValue: errno))) }
                return withUnsafeBytes(of: system.machine) { bytes in unsafe String(decoding: bytes.prefix { unit in unit != 0 }, as: UTF8.self) }
            },
            productVersion: Result { () throws(HostFailure) -> String in try Sysctl.string("kern.osproductversion") },
            buildVersion: Result { () throws(HostFailure) -> String in try Sysctl.string([CTL_KERN, KERN_OSVERSION]) },
            bootSessionUUID: Result { () throws(HostFailure) -> UUID in
                let text: String = try Sysctl.string("kern.bootsessionuuid")
                guard let session = UUID(uuidString: text) else { throw HostFailure(subject: "kern.bootsessionuuid", reason: .malformed(text)) }
                return session
            },
            hvVMMPresent: Result { () throws(HostFailure) -> Bool in try Sysctl.value("kern.hv_vmm_present", Int32()) != 0 },
            performanceLevels: Result { () throws(HostFailure) -> [PerformanceLevel] in
                try (0..<Sysctl.value("hw.nperflevels", Int32())).map { (level: Int32) throws(HostFailure) -> PerformanceLevel in try PerformanceLevel(level: level) }
            },
        )
    }
}
