private import CoreFoundation
private import Foundation
package import IOKit
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.package) package struct RegistryEntry: Sendable {
    @Init(label: "_") package let object: io_registry_entry_t

    package var id: UInt64? {
        var id: UInt64 = 0
        return unsafe IORegistryEntryGetRegistryEntryID(object, &id) == KERN_SUCCESS ? id : nil
    }

    package func conforms(to className: String) -> Bool { unsafe IOObjectConformsTo(object, className) != 0 }

    package func property(_ key: String) -> Any? { unsafe IORegistryEntryCreateCFProperty(object, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }

    package func parents<Value>(_ read: (Self) -> Value) -> [Value]? {
        var iterator = io_iterator_t()
        let status = unsafe IORegistryEntryGetParentIterator(object, kIOServicePlane, &iterator)
        defer { _ = IOObjectRelease(iterator) }
        let values = sequence(state: iterator) { iterator in IOIteratorNext(iterator) }.prefix { parent in parent != IO_OBJECT_NULL }.map { parent -> Value in
            defer { _ = IOObjectRelease(parent) }
            return read(Self(parent))
        }
        return status == KERN_SUCCESS && IOIteratorIsValid(iterator) != 0 ? values : nil
    }
}
