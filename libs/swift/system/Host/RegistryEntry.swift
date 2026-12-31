internal import Foundation
internal import IOKit

// --- [TYPES] ---------------------------------------------------------------------------

struct RegistryEntry: ~Copyable {
    private let entry: io_registry_entry_t

    init?(matching service: String) {
        let entry = unsafe IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(service))
        switch entry {
        case IO_OBJECT_NULL: return nil
        default: self.entry = entry
        }
    }

    deinit { _ = IOObjectRelease(entry) }

    subscript(key: String) -> Any? { unsafe IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }

    func properties(for query: HostQuery) throws(HostError) -> [String: Any] {
        var copied: Unmanaged<CFMutableDictionary>?
        let status = unsafe IORegistryEntryCreateCFProperties(entry, &copied, kCFAllocatorDefault, 0)
        let properties = unsafe copied?.takeRetainedValue()
        try query.check(status)
        return try query.decode(properties)
    }
}
