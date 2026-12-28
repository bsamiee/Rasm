internal import Algorithms
internal import CoreFoundation
public import CoreHID
internal import Foundation
internal import IOKit.hid
internal import IOKit.hidsystem
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public enum UserKeyMappings: Hashable, Sendable {
    case allKeyboards
    case keyboard(UInt64)

    public struct Keyboard: Identifiable, Equatable, Sendable {
        public let id: UInt64
        public let productName: String?
        public let transport: String?
    }

    @MemberwiseInit(.public) public struct Change: Equatable, Sendable {
        @Init(default: nil) public let expected: [HIDUsage]?
        public let replacement: [HIDUsage]
    }

    public static var keyboards: [Keyboard] {
        get throws(KeyboardError) {
            try services(of: IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)).map { id, service in
                Keyboard(
                    id: id, productName: IOHIDServiceClientCopyProperty(service, kIOHIDProductKey as CFString) as? String,
                    transport: IOHIDServiceClientCopyProperty(service, kIOHIDTransportKey as CFString) as? String)
            }.sorted(using: KeyPathComparator(\.id))
        }
    }

    public static func arrivals() async -> some AsyncSequence<Void, any Error> & Sendable {
        let manager = HIDDeviceManager()
        let keyboards = [HIDUsage.GenericDesktopUsage.keyboard, .keypad].map { usage in HIDDeviceManager.DeviceMatchingCriteria(primaryUsage: .genericDesktop(usage)) }
        return await manager.monitorNotifications(matchingCriteria: keyboards).filter { [manager] notification in
            withExtendedLifetime(manager) {
                switch notification {
                case .deviceMatched: true
                case .deviceRemoved: false
                @unknown default: false
                }
            }
        }.map { _ in () }
    }

    private static func services(of client: IOHIDEventSystemClient) throws(KeyboardError) -> [(id: UInt64, service: IOHIDServiceClient)] {
        switch IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] {
        case let services?:
            services.filter { service in [kHIDUsage_GD_Keyboard, kHIDUsage_GD_Keypad].contains { usage in IOHIDServiceClientConformsTo(service, UInt32(kHIDPage_GenericDesktop), UInt32(usage)) != 0 } }
                .compactMap { service in (IOHIDServiceClientGetRegistryID(service) as? UInt64).map { id in (id, service) } }
        case nil: throw .keyboards
        }
    }

    // --- [MAPPINGS]

    public func destinations(of sources: Set<HIDUsage>) throws(KeyboardError) -> [HIDUsage: [HIDUsage]] {
        let property = try property()
        return try Self.destinations(of: sources, in: Self.entries(in: property.read()))
    }

    @discardableResult public func apply(_ changes: [HIDUsage: Change]) throws(KeyboardError) -> [HIDUsage: [HIDUsage]] {
        let property = try property()
        return try Self.apply(changes, read: { () throws(KeyboardError) in try Self.entries(in: property.read()) }, write: { entries in property.write(entries as CFArray) })
    }

    static func apply(_ changes: [HIDUsage: Change], read: () throws(KeyboardError) -> [NSDictionary], write: ([NSDictionary]) -> Bool) throws(KeyboardError) -> [HIDUsage: [HIDUsage]] {
        let current = try read()
        let (edited, previous) = try entries(current, applying: changes)
        try expect(current, read)
        switch edited == current || write(edited) {
        case true: ()
        case false: throw .mappingRefused
        }
        try expect(edited, read)
        return previous
    }

    private static func expect(_ expected: [NSDictionary], _ read: () throws(KeyboardError) -> [NSDictionary]) throws(KeyboardError) {
        let changed = try read().difference(from: expected)
        switch changed.first {
        case .insert(_, let entry, _)?, .remove(_, let entry, _)?: throw .mappingConflict(usage(kIOHIDKeyboardModifierMappingSrcKey, in: entry))
        case nil: ()
        }
    }

    private func property() throws(KeyboardError) -> (read: () -> CFTypeRef?, write: (CFArray) -> Bool) {
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        let key = kIOHIDUserKeyUsageMapKey as CFString
        switch self {
        case .allKeyboards: return ({ IOHIDEventSystemClientCopyProperty(client, key) }, { entries in IOHIDEventSystemClientSetProperty(client, key, entries) })
        case .keyboard(let id):
            switch try Self.services(of: client).first(where: { entry in entry.id == id })?.service {
            case let service?: return ({ IOHIDServiceClientCopyProperty(service, key) }, { entries in IOHIDServiceClientSetProperty(service, key, entries) })
            case nil: throw .keyboard(id)
            }
        }
    }

    private static func entries(in value: CFTypeRef?) throws(KeyboardError) -> [NSDictionary] {
        switch value.map({ value in value as? [NSDictionary] }) {
        case let entries??: entries
        case nil: []
        case .some(nil): throw .malformedMapping(nil)
        }
    }

    private static func usage(_ key: String, in entry: NSDictionary) -> HIDUsage? { (entry[key] as? UInt64).flatMap(HIDUsage.init(mapping:)) }

    static func destinations(of sources: Set<HIDUsage>, in entries: [NSDictionary]) throws(KeyboardError) -> [HIDUsage: [HIDUsage]] {
        let pairs = try entries.map { entry throws(KeyboardError) -> (source: HIDUsage, destination: HIDUsage)? in
            switch (usage(kIOHIDKeyboardModifierMappingSrcKey, in: entry), usage(kIOHIDKeyboardModifierMappingDstKey, in: entry)) {
            case (let source?, _) where !sources.contains(source): nil
            case (let source?, let destination?): (source, destination)
            case (let source?, nil): throw .malformedMapping(source)
            case (nil, _): nil
            }
        }
        return Dictionary(grouping: pairs.compactMap(\.self), by: \.source).mapValues { pairs in pairs.map(\.destination) }
    }

    static func entries(_ entries: [NSDictionary], applying changes: [HIDUsage: Change]) throws(KeyboardError) -> (edited: [NSDictionary], previous: [HIDUsage: [HIDUsage]]) {
        let current = try destinations(of: Set(changes.keys), in: entries)
        let ordered = changes.sorted { lhs, rhs in lhs.key.mapping < rhs.key.mapping }
        switch ordered.first(where: { source, change in change.expected != nil && change.expected != current[source, default: []] }) {
        case let conflict?: throw .mappingConflict(conflict.key)
        case nil:
            let edited = ordered.filter { source, change in current[source, default: []] != change.replacement }
            let sources = Set(edited.map(\.key))
            let kept = entries.filter { entry in usage(kIOHIDKeyboardModifierMappingSrcKey, in: entry).map(sources.contains) != true }
            let replacements = edited.flatMap { source, change in
                change.replacement.map { destination in [kIOHIDKeyboardModifierMappingSrcKey: source.mapping, kIOHIDKeyboardModifierMappingDstKey: destination.mapping] as NSDictionary }
            }
            return (kept + replacements, changes.mapKeyedValues { source, _ in current[source, default: []] })
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDUsage {
    package init?(mapping: UInt64) {
        switch (UInt16(exactly: mapping >> 32), UInt16(exactly: mapping & 0xFFFF_FFFF)) {
        case (let page?, let usage?): self.init(page: page, usage: usage)
        case (nil, _), (_, nil): return nil
        }
    }

    package var mapping: UInt64 { UInt64(page) << 32 | UInt64(usage ?? 0) }
}
