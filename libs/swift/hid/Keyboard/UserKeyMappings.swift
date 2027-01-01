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

    // --- [DISCOVERY]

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

    package static var hasKeyboardService: Bool { get throws(KeyboardError) { try !services(of: IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)).isEmpty } }

    public static func arrivals() async -> some AsyncSequence<Void, any Error> & Sendable { await arrivals(from: discovery()) }

    package static func discovery() async -> HIDDiscovery {
        await HIDDiscovery(matching: [HIDUsage.genericDesktop(.keyboard), .genericDesktop(.keypad)].flatMap { usage in [.init(primaryUsage: usage), .init(deviceUsages: [usage])] })
    }

    static func arrivals(from discovery: HIDDiscovery) -> some AsyncSequence<Void, any Error> & Sendable {
        discovery.compactMap { change -> Void? in
            switch change {
            case .matched: ()
            case .removed: nil
            }
        }
    }

    private static func services(of client: IOHIDEventSystemClient) throws(KeyboardError) -> [(id: UInt64?, service: IOHIDServiceClient)] {
        try KeyboardError.require(
            client.services { service in [kHIDUsage_GD_Keyboard, kHIDUsage_GD_Keypad].contains { usage in IOHIDServiceClientConformsTo(service, UInt32(kHIDPage_GenericDesktop), UInt32(usage)) != 0 }
            }, or: .keyboards)
    }

    // --- [MAPPINGS]

    public func destinations(of sources: Set<HIDUsage>) throws(KeyboardError) -> [HIDUsage: [HIDUsage]] { try observedDestinations(of: sources) ?? [:] }

    package func observedDestinations(of sources: Set<HIDUsage>) throws(KeyboardError) -> [HIDUsage: [HIDUsage]]? {
        try withProperty { read, _ throws(KeyboardError) in try read().map { entries throws(KeyboardError) in try Self.destinations(of: sources, in: entries) } }
    }

    @discardableResult public func apply(_ changes: [HIDUsage: Change], allowingUnset: Bool = true, beforeWrite: () throws(KeyboardError) -> Void = {}) throws(KeyboardError) -> [HIDUsage: [HIDUsage]]
    { try withProperty { read, write throws(KeyboardError) in try Self.apply(changes, allowingUnset: allowingUnset, read: read, beforeWrite: beforeWrite, write: write) } }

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

    static func destinations(of sources: Set<HIDUsage>, in entries: [NSDictionary]) throws(KeyboardError) -> [HIDUsage: [HIDUsage]] {
        let rows = Dictionary(grouping: entries, by: \.mappingSource)
        let found = try Set(sources.lazy.map(\.canonical)).map { source throws(KeyboardError) in
            try (
                source,
                rows[source.mapping, default: []].map { entry throws(KeyboardError) in
                    try KeyboardError.require(RegistryEntry.integer(entry[kIOHIDKeyboardModifierMappingDstKey]).flatMap(HIDUsage.init(mapping:)), or: .malformedMapping(source))
                }
            )
        }
        return Dictionary(uniqueKeysWithValues: found.filter { _, destinations in !destinations.isEmpty })
    }

    static func entries(_ entries: [NSDictionary], applying changes: [HIDUsage: Change]) throws(KeyboardError) -> (edited: [NSDictionary], previous: [HIDUsage: [HIDUsage]]) {
        let current = try destinations(of: Set(changes.keys), in: entries)
        let ordered = try changes.map { source, change throws(KeyboardError) in (key: try source.mapping, source: source.canonical, change: change) }.sorted { first, second in first.key < second.key }
        let repeated = ordered.adjacentPairs().first { first, second in first.key == second.key }?.0
        let refused = ordered.first { _, source, change in change.expected.map { expected in expected.map(\.canonical) != current[source, default: []] } ?? false }
        try KeyboardError.require(repeated == nil && refused == nil, .mappingConflict((repeated ?? refused)?.source))
        let edited = ordered.filter { _, source, change in change.replacement.map(\.canonical) != current[source, default: []] }
        let sources = Set(edited.map(\.key))
        let kept = entries.filter { entry in entry.mappingSource.map(sources.contains) != true }
        let replacements = try edited.flatMap { key, _, change in change.replacement.map { destination in (key, destination) } }.map { key, destination throws(KeyboardError) in
            [kIOHIDKeyboardModifierMappingSrcKey: key, kIOHIDKeyboardModifierMappingDstKey: try destination.mapping] as NSDictionary
        }
        return (kept + replacements, Dictionary(uniqueKeysWithValues: ordered.map { _, source, _ in (source, current[source, default: []]) }))
    }

    private static func expect(_ expected: [NSDictionary]?, _ observed: [NSDictionary]?) throws(KeyboardError) {
        func changedSource() -> HIDUsage? {
            let changes: CollectionDifference<NSDictionary>? = observed.flatMap { observed in expected.map { expected in observed.difference(from: expected) } }
            return changes?.firstNonNil { change in
                switch change {
                case .insert(_, let entry, _), .remove(_, let entry, _): entry.mappingSource.flatMap(HIDUsage.init(mapping:))
                }
            }
        }
        try KeyboardError.require(expected == observed, .mappingConflict(changedSource()))
    }

    private func withProperty<Value>(_ body: (() throws(KeyboardError) -> [NSDictionary]?, (CFArray) -> Bool) throws(KeyboardError) -> Value) throws(KeyboardError) -> Value {
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        defer { extendLifetime(client) }
        let key = kIOHIDUserKeyUsageMapKey as CFString
        func entries(_ value: CFTypeRef?) throws(KeyboardError) -> [NSDictionary]? {
            try value.map { value throws(KeyboardError) in try KeyboardError.require(value as? [NSDictionary], or: .malformedMapping(nil)) }
        }
        switch self {
        case .allKeyboards:
            return try body({ () throws(KeyboardError) in try entries(IOHIDEventSystemClientCopyProperty(client, key)) }, { entries in IOHIDEventSystemClientSetProperty(client, key, entries) })
        case .keyboard(let id):
            let matches = try Self.services(of: client).filter { entry in entry.id == id }
            let service = try KeyboardError.require(matches.count == 1 ? matches[0].service : nil, or: .keyboard(id))
            return try body({ () throws(KeyboardError) in try entries(IOHIDServiceClientCopyProperty(service, key)) }, { entries in IOHIDServiceClientSetProperty(service, key, entries) })
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSDictionary { fileprivate var mappingSource: UInt64? { RegistryEntry.integer(self[kIOHIDKeyboardModifierMappingSrcKey]) } }

extension HIDUsage {
    package init?(mapping: UInt64) {
        switch (UInt16(exactly: mapping >> 32), UInt16(exactly: mapping & 0xFFFF_FFFF)) {
        case (let page?, let usage?): self.init(page: page, usage: usage)
        case (nil, _), (_, nil): return nil
        }
    }

    package var mapping: UInt64 { get throws(KeyboardError) { try UInt64(page) << 32 | UInt64(KeyboardError.require(usage, or: .malformedMapping(self))) } }
}
