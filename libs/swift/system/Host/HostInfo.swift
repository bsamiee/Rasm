package import Darwin
import Encoding
package import Foundation
import IOKit
package import Processes
import System

// --- [MODELS] --------------------------------------------------------------------------

package struct HostInfo: Sendable {
    package struct PerformanceLevel: Sendable {
        package let name: String
        package let logicalCPU: Int
    }

    package let platformUUID: UUID
    package let product: String
    package let cpuType: cpu_type_t
    package let productVersion: String
    package let buildVersion: String
    package let bootSessionUUID: UUID
    package let hvVMMPresent: Bool
    package let performanceLevels: [PerformanceLevel]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Data {
    init(sysctl name: String) throws(ProcessFailure) {
        var size: Int = 0
        guard unsafe sysctlbyname(name, nil, &size, nil, 0) == 0 else { throw ProcessFailure(subject: name, reason: .system(Errno(rawValue: errno))) }
        var reply = Data(count: size)
        let read: Int32 = unsafe reply.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Int32 in unsafe sysctlbyname(name, buffer.baseAddress, &size, nil, 0) }
        guard read == 0 else { throw ProcessFailure(subject: name, reason: .system(Errno(rawValue: errno))) }
        self = reply.prefix(size)
    }
}

extension String {
    init(sysctl name: String) throws(ProcessFailure) {
        let reply: Data = try Data(sysctl: name)
        guard let text = String(validating: reply.prefix { (unit: UInt8) -> Bool in unit != 0 }, as: UTF8.self) else {
            throw ProcessFailure(subject: name, reason: .corrupt(CocoaError(.coderReadCorrupt) as NSError))
        }
        self = text
    }
}

func sysctl<Value: BitwiseCopyable>(_ name: String, as _: Value.Type) throws(ProcessFailure) -> Value {
    let reply: Data = try Data(sysctl: name)
    guard reply.count == MemoryLayout<Value>.size, let value = reply.bytes.loadUnaligned(fromByteOffset: 0, as: Value.self) else {
        throw ProcessFailure(subject: name, reason: .corrupt(CocoaError(.coderReadCorrupt) as NSError))
    }
    return value
}

extension HostInfo {
    package init() throws(ProcessFailure) {
        let root: io_registry_entry_t = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { _ = IOObjectRelease(root) }
        let registered: CFTypeRef? = unsafe IORegistryEntrySearchCFProperty(root, kIOServicePlane, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively))
        guard let registered else { throw ProcessFailure(subject: kIOPlatformUUIDKey, reason: .notFound) }
        guard let platformUUID = (registered as? String).flatMap(UUID.init(uuidString:)) else {
            throw ProcessFailure(subject: kIOPlatformUUIDKey, reason: .corrupt(CocoaError(.coderReadCorrupt) as NSError))
        }
        let session = "kern.bootsessionuuid"
        guard let bootSessionUUID = try UUID(uuidString: String(sysctl: session)) else { throw ProcessFailure(subject: session, reason: .corrupt(CocoaError(.coderReadCorrupt) as NSError)) }
        let levels: Int32 = try sysctl("hw.nperflevels", as: Int32.self)
        try self.init(
            platformUUID: platformUUID,
            product: String(sysctl: "hw.product"),
            cpuType: sysctl("hw.cputype", as: cpu_type_t.self),
            productVersion: String(sysctl: "kern.osproductversion"),
            buildVersion: String(sysctl: "kern.osversion"),
            bootSessionUUID: bootSessionUUID,
            hvVMMPresent: sysctl("kern.hv_vmm_present", as: Int32.self) != 0,
            performanceLevels: (0..<levels).map { (level: Int32) throws(ProcessFailure) -> PerformanceLevel in
                try PerformanceLevel(name: String(sysctl: "hw.perflevel\(level).name"), logicalCPU: Int(sysctl("hw.perflevel\(level).logicalcpu", as: Int32.self)))
            },
        )
    }
}
