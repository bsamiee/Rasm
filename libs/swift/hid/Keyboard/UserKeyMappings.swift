internal import Algorithms
internal import CoreFoundation
public import CoreHID
internal import Encoding
internal import Foundation
package import HIDDevices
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
            let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
            defer { extendLifetime(client) }
            return try services(of: client).compactMap { id, service in
                id.map { id in
                    Keyboard(
                        id: id, productName: IOHIDServiceClientCopyProperty(service, kIOHIDProductKey as CFString) as? String,
                        transport: IOHIDServiceClientCopyProperty(service, kIOHIDTransportKey as CFString) as? String)
                }
            }.sorted(using: KeyPathComparator(\.id))
        }
    }

    package static var hasKeyboardService: Bool {
        get throws(KeyboardError) { try !services(of: IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)).isEmpty }
    }

    private static func services(of client: IOHIDEventSystemClient) throws(KeyboardError) -> [(id: UInt64?, service: IOHIDServiceClient)] {
        try KeyboardError.require(
            client.services { service in
                [kHIDUsage_GD_Keyboard, kHIDUsage_GD_Keypad].contains { usage in IOHIDServiceClientConformsTo(service, UInt32(kHIDPage_GenericDesktop), UInt32(usage)) != 0 }
            }, or: .keyboards)
    }

    // --- [DISCOVERY]

    package static func discovery() async -> HIDDiscovery {
        await HIDDiscovery(matching: [HIDUsage.genericDesktop(.keyboard), .genericDesktop(.keypad)].flatMap { usage in [.init(primaryUsage: usage), .init(deviceUsages: [usage])] })
    }

    public static func arrivals() async -> some AsyncSequence<Void, any Error> & Sendable { await arrivals(from: discovery()) }

    static func arrivals(from discovery: HIDDiscovery) -> some AsyncSequence<Void, any Error> & Sendable {
        discovery.compactMap { change -> Void? in
            switch change {
            case .matched: ()
            case .removed: nil
            }
        }
    }

    // --- [MAPPINGS]

    public func destinations(of sources: Set<HIDUsage>) throws(KeyboardError) -> [HIDUsage: [HIDUsage]] { try observedDestinations(of: sources) ?? [:] }

    package func observedDestinations(of sources: Set<HIDUsage>) throws(KeyboardError) -> [HIDUsage: [HIDUsage]]? {
        try property().read().map { entries throws(KeyboardError) in try Self.destinations(of: sources, in: entries) }
    }

    @discardableResult public func apply(
        _ changes: [HIDUsage: Change], allowingUnset: Bool = true, beforeWrite: () throws(KeyboardError) -> Void = {}
    ) throws(KeyboardError) -> [HIDUsage: [HIDUsage]] {
        let property = try property()
        return try Self.apply(changes, allowingUnset: allowingUnset, read: property.read, beforeWrite: beforeWrite, write: property.write)
    }

    static func apply(
        _ changes: [HIDUsage: Change], allowingUnset: Bool, read: () throws(KeyboardError) -> [NSDictionary]?, beforeWrite: () throws(KeyboardError) -> Void, write: (CFArray) -> Bool
    ) throws(KeyboardError) -> [HIDUsage: [HIDUsage]] {
        let initial = try read()
        let current = try KeyboardError.require(initial ?? (allowingUnset ? [] : nil), or: .mappingUnavailable)
        let (edited, previous) = try entries(current, applying: changes)
        try expect(initial, read())
        switch edited {
        case current: return previous
        default:
            let replacement = edited as CFArray
            try beforeWrite()
            try KeyboardError.require(write(replacement), .mappingRefused)
            do throws(KeyboardError) { try expect(edited, KeyboardError.require(read(), or: .mappingUnavailable)) } catch { throw .mappingReadback(previous: previous, cause: error) }
            return previous
        }
    }

    private static func expect(_ expected: [NSDictionary]?, _ observed: [NSDictionary]?) throws(KeyboardError) {
        let changed = expected.flatMap { expected in observed.map { observed in observed.difference(from: expected) } }?.firstNonNil { change in
            switch change {
            case .insert(_, let entry, _), .remove(_, let entry, _): (entry[kIOHIDKeyboardModifierMappingSrcKey] as? UInt64).flatMap(HIDUsage.init(mapping:))
            }
        }
        try KeyboardError.require(expected == observed, .mappingConflict(changed))
    }

    private func property() throws(KeyboardError) -> (read: () throws(KeyboardError) -> [NSDictionary]?, write: (CFArray) -> Bool) {
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        let key = kIOHIDUserKeyUsageMapKey as CFString
        func entries(_ value: CFTypeRef?) throws(KeyboardError) -> [NSDictionary]? {
            try value.map { value throws(KeyboardError) in try KeyboardError.require(value as? [NSDictionary], or: .malformedMapping(nil)) }
        }
        switch self {
        case .allKeyboards:
            return (
                { () throws(KeyboardError) in try entries(IOHIDEventSystemClientCopyProperty(client, key)) }, { entries in IOHIDEventSystemClientSetProperty(client, key, entries) }
            )
        case .keyboard(let id):
            let matches = try Self.services(of: client).filter { entry in entry.id == id }
            let service = try KeyboardError.require(matches.count == 1 ? matches[0].service : nil, or: .keyboard(id))
            return (
                { () throws(KeyboardError) in try entries(withExtendedLifetime(client) { IOHIDServiceClientCopyProperty(service, key) }) },
                { entries in withExtendedLifetime(client) { IOHIDServiceClientSetProperty(service, key, entries) } }
            )
        }
    }

    static func destinations(of sources: Set<HIDUsage>, in entries: [NSDictionary]) throws(KeyboardError) -> [HIDUsage: [HIDUsage]] {
        let rows = Dictionary(grouping: entries) { entry in entry[kIOHIDKeyboardModifierMappingSrcKey] as? UInt64 }
        let found = try sources.map { source throws(KeyboardError) in
            try (source, rows[source.mapping, default: []].map { entry throws(KeyboardError) in
                try KeyboardError.require((entry[kIOHIDKeyboardModifierMappingDstKey] as? UInt64).flatMap(HIDUsage.init(mapping:)), or: .malformedMapping(source))
            })
        }
        return Dictionary(uniqueKeysWithValues: found.filter { _, destinations in !destinations.isEmpty })
    }

    static func entries(_ entries: [NSDictionary], applying changes: [HIDUsage: Change]) throws(KeyboardError) -> (edited: [NSDictionary], previous: [HIDUsage: [HIDUsage]]) {
        let current = try destinations(of: Set(changes.keys), in: entries)
        let ordered = try changes.map { source, change throws(KeyboardError) in (key: try source.mapping, source: source, change: change) }.sorted { first, second in first.key < second.key }
        let repeated = ordered.adjacentPairs().first { first, second in first.key == second.key }?.0
        let refused = ordered.first { _, source, change in change.expected.map { expected in expected.map(\.canonical) != current[source, default: []] } ?? false }
        try KeyboardError.require(repeated == nil && refused == nil, .mappingConflict((repeated ?? refused)?.source))
        let edited = ordered.filter { _, source, change in change.replacement.map(\.canonical) != current[source, default: []] }
        let sources = Set(edited.map(\.key))
        let kept = entries.filter { entry in (entry[kIOHIDKeyboardModifierMappingSrcKey] as? UInt64).map(sources.contains) != true }
        let replacements = try edited.flatMap { key, _, change in change.replacement.map { destination in (key, destination) } }.map { key, destination throws(KeyboardError) in
            [kIOHIDKeyboardModifierMappingSrcKey: key, kIOHIDKeyboardModifierMappingDstKey: try destination.mapping] as NSDictionary
        }
        return (kept + replacements, changes.mapKeyedValues { source, _ in current[source, default: []] })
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

    package var mapping: UInt64 {
        get throws(KeyboardError) { try UInt64(page) << 32 | UInt64(KeyboardError.require(usage, or: .malformedMapping(self))) }
    }
}
