private import Algorithms
private import CoreFoundation
private import Encoding
private import Foundation
package import IOKit
internal import IOKit.hid
private import IOKit.usb
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.package) package struct RegistryEntry: Sendable {
    final class Device: Sendable {
        let entry: RegistryEntry
        let id: UInt64

        init?(retaining device: IOHIDDevice) {
            defer { extendLifetime(device) }
            let entry = RegistryEntry(IOHIDDeviceGetService(device))
            switch entry.id {
            case let id? where IOObjectRetain(entry.object) == KERN_SUCCESS: (self.entry, self.id) = (entry, id)
            default: return nil
            }
        }

        init?(matching id: UInt64) {
            let query: CFMutableDictionary? = IORegistryEntryIDMatching(id)
            let entry = RegistryEntry(query.map { IOServiceGetMatchingService(kIOMainPortDefault, $0) } ?? IO_OBJECT_NULL)
            switch entry.object {
            case IO_OBJECT_NULL: return nil
            case _ where entry.id == id && entry.conforms(to: kIOHIDDeviceKey): (self.entry, self.id) = (entry, id)
            default:
                _ = IOObjectRelease(entry.object)
                return nil
            }
        }

        deinit { _ = IOObjectRelease(entry.object) }

        var isAttached: Bool { withExtendedLifetime(self) { unsafe IORegistryEntryInPlane($0.entry.object, kIOServicePlane) != 0 } }

        func descendants(matching accepts: (UInt64) -> Bool) throws(DeviceError) -> Set<UInt64> {
            defer { extendLifetime(self) }
            func owner(_ parent: RegistryEntry, _ parentID: UInt64) -> Bool? { parent.conforms(to: kIOHIDDeviceKey) ? parentID == id : nil }
            let matches = try entry.entries(IOOptionBits(kIORegistryIterateRecursively)) { child throws(DeviceError) -> UInt64? in
                let candidate = try DeviceError.require(child.id, or: .inputLost)
                let eligible = accepts(candidate) && !child.conforms(to: kIOHIDDeviceKey)
                let owned = eligible ? try child.parents(from: [candidate], until: owner) { !$0.isEmpty && $0.allSatisfy(\.self) } : false
                return owned ? candidate : nil
            }
            return Set(try DeviceError.require(matches, or: .inputLost).compacted())
        }
    }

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

    static func flag(_ value: Any?) -> Bool? {
        switch value {
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): number.boolValue
        default: integer(value).flatMap { (number: UInt8) in number <= 1 ? number == 1 : nil }
        }
    }

    package func firstParent<Value>(_ read: (Self) -> Value?) -> Value? { entries(IOOptionBits(kIORegistryIterateParents), read)?.firstNonNil(\.self) }

    static func usbInterfaceNumber(for device: Device?, read: (String) -> Any?) -> UInt8? {
        switch read(kUSBHostMatchingPropertyInterfaceNumber) {
        case let stated?: return Self.integer(stated)
        case nil:
            do throws(DeviceError) {
                let node = try device?.entry.parents(from: [], until: { parent, id in parent.usbNode(id: id) }, merging: { .service(parents: $0) })
                return node?.interfaceNumber
            } catch { return nil }
        }
    }

    private func usbNode(id: UInt64) -> HIDDiscovery.ReportCollection.USBNode? {
        switch (conforms(to: kIOUSBHostInterfaceClassName), conforms(to: kIOUSBHostDeviceClassName)) {
        case (true, _): .interface(id: id, number: Self.integer(property(kUSBHostMatchingPropertyInterfaceNumber)))
        case (false, true): .device
        case (false, false): conforms(to: kIOHIDDeviceKey) ? .ambiguous : nil
        }
    }

    private func parents<Value>(from path: Set<UInt64>, until boundary: (Self, UInt64) -> Value?, merging combine: ([Value]) -> Value) throws(DeviceError) -> Value {
        let owners = try entries(IOOptionBits(kIORegistryIterateParents)) { parent throws(DeviceError) -> Value in
            let id = try DeviceError.require(parent.id, or: .inputLost)
            try DeviceError.require(!path.contains(id), .inputLost)
            switch boundary(parent, id) {
            case let owner?: return owner
            case nil: return try parent.parents(from: path.union([id]), until: boundary, merging: combine)
            }
        }
        return combine(try DeviceError.require(owners, or: .inputLost))
    }

    private func entries<Value, Failure: Error>(_ options: IOOptionBits, _ read: (Self) throws(Failure) -> Value) throws(Failure) -> [Value]? {
        var iterator = io_iterator_t()
        let available = unsafe object != IO_OBJECT_NULL && IORegistryEntryCreateIterator(object, kIOServicePlane, options, &iterator) == KERN_SUCCESS && iterator != IO_OBJECT_NULL
        return try (available ? iterator : nil).flatMap { iterator throws(Failure) in
            defer { _ = IOObjectRelease(iterator) }
            let entries = sequence(state: iterator) { cursor -> io_registry_entry_t? in
                let entry = IOIteratorNext(cursor)
                return entry == IO_OBJECT_NULL ? nil : entry
            }
            let result = try entries.map { entry throws(Failure) in
                defer { _ = IOObjectRelease(entry) }
                return try read(Self(entry))
            }
            return IOIteratorIsValid(iterator) != 0 ? result : nil
        }
    }
}
