private import Algorithms
private import CoreFoundation
private import Foundation
package import IOKit
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.package) package struct RegistryEntry: Sendable {
    @Init(label: "_") package let object: io_registry_entry_t

    package var id: UInt64? {
        var id: UInt64 = 0
        return unsafe object != IO_OBJECT_NULL && IORegistryEntryGetRegistryEntryID(object, &id) == KERN_SUCCESS && id != 0 ? id : nil
    }

    package func conforms(to className: String) -> Bool { unsafe IOObjectConformsTo(object, className) != 0 }

    package func property(_ key: String) -> Any? { unsafe IORegistryEntryCreateCFProperty(object, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }

    package static func integer<Value: FixedWidthInteger>(_ value: Any?) -> Value? {
        switch value {
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID() && !CFNumberIsFloatType(number): number as? Value
        default: nil
        }
    }

    package func firstParent<Value>(_ read: (Self) -> Value?) -> Value? {
        withParents { iterator in
            sequence(state: iterator) { iterator in IOIteratorNext(iterator) }.lazy.prefix { $0 != IO_OBJECT_NULL }.firstNonNil { parent in
                defer { _ = IOObjectRelease(parent) }
                return read(Self(parent))
            }
        }
    }

    func parents<Value>(_ read: (Self) -> Value) -> [Value]? {
        withParents { iterator in
            let values = sequence(state: iterator) { iterator in IOIteratorNext(iterator) }.prefix { parent in parent != IO_OBJECT_NULL }.map { parent -> Value in
                defer { _ = IOObjectRelease(parent) }
                return read(Self(parent))
            }
            return IOIteratorIsValid(iterator) != 0 ? values : nil
        }
    }

    private func withParents<Value>(_ body: (io_iterator_t) -> Value?) -> Value? {
        var iterator = io_iterator_t()
        let available = unsafe object != IO_OBJECT_NULL && IORegistryEntryGetParentIterator(object, kIOServicePlane, &iterator) == KERN_SUCCESS && iterator != IO_OBJECT_NULL
        return (available ? iterator : nil).flatMap { iterator in
            defer { _ = IOObjectRelease(iterator) }
            return body(iterator)
        }
    }
}
