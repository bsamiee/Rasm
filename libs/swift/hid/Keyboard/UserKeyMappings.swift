internal import Algorithms
internal import CoreFoundation
public import CoreHID
internal import Encoding
internal import Foundation
public import HIDDevices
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
        public let standardType: KeyboardReport.StandardType?
    }

    @MemberwiseInit(.public) public struct Change: Equatable, Sendable {
        @Init(default: nil) public let expected: [HIDUsage]?
        public let replacement: [HIDUsage]
    }

    // --- [DISCOVERY]

    private static let usages: [HIDUsage.GenericDesktopUsage] = [.keyboard, .keypad]

    public static var keyboards: [Keyboard] {
        get throws(KeyboardError) {
            let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
            defer { extendLifetime(client) }
            return try services(of: client).compactMap { id, service in
                id.map { id in
                    func property(_ key: String) -> CFTypeRef? { IOHIDServiceClientCopyProperty(service, key as CFString) }
                    return Keyboard(
                        id: id, productName: property(kIOHIDProductKey) as? String, transport: property(kIOHIDTransportKey) as? String,
                        standardType: KeyboardReport.StandardType(
                            standard: RegistryEntry.integer(property(kIOHIDStandardTypeKey)), layout: RegistryEntry.integer(property(kIOHIDKeyboardLayoutValueKey))))
                }
            }.sorted(using: KeyPathComparator(\.id))
        }
    }

    package static var hasKeyboardService: Bool { get throws(KeyboardError) { try !services(of: IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)).isEmpty } }

    public static func arrivals() async -> some AsyncSequence<Void, any Error> & Sendable { await arrivals(from: discovery()) }

    public static func discovery() async -> HIDDiscovery {
        await HIDDiscovery(matching: usages.flatMap { usage in [.init(primaryUsage: .genericDesktop(usage)), .init(deviceUsages: [.genericDesktop(usage)])] })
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
            client.services { service in usages.contains { usage in IOHIDServiceClientConformsTo(service, UInt32(HIDUsage.GenericDesktopUsage.page), UInt32(usage.rawValue)) != 0 } }, or: .keyboards)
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
        case nil: return previous
        case let edited?:
            let replacement = edited as CFArray
            try beforeWrite()
            try KeyboardError.require(write(replacement), .mappingRefused)
            do throws(KeyboardError) { try expect(edited, KeyboardError.require(read(), or: .mappingUnavailable)) } catch { throw .mappingReadback(previous: previous, cause: error) }
            return previous
        }
    }

    static func destinations(of sources: Set<HIDUsage>, in entries: [NSDictionary]) throws(KeyboardError) -> [HIDUsage: [HIDUsage]] {
        let requested = try sources.lazy.map(\.canonical).uniqued().map { source throws(KeyboardError) in (key: try source.mapping, source: source) }
        return try mappings(for: requested, in: entries).destinations.filter { _, destinations in !destinations.isEmpty }
    }

    private static func mappings(
        for sources: some Sequence<(key: UInt64, source: HIDUsage)>, in entries: [NSDictionary]
    ) throws(KeyboardError) -> (rows: [UInt64?: [Int]], destinations: [HIDUsage: [HIDUsage]]) {
        let rows = entries.indices.grouped { entries[$0].mappingSource }
        let found = try sources.map { key, source throws(KeyboardError) in
            let destinations = try rows[key, default: []].map { index throws(KeyboardError) in
                try KeyboardError.require(entries[index].mappingDestination.flatMap(HIDUsage.init(mapping:)), or: .malformedMapping(source))
            }
            return (source, destinations)
        }
        return (rows, Dictionary(uniqueKeysWithValues: found))
    }

    private static func entries(_ entries: [NSDictionary], applying changes: [HIDUsage: Change]) throws(KeyboardError) -> (edited: [NSDictionary]?, previous: [HIDUsage: [HIDUsage]]) {
        let ordered = try changes.map { source, change throws(KeyboardError) in (key: try source.mapping, source: source, change: change) }.sorted { first, second in first.key < second.key }
        let repeated = ordered.adjacentPairs().first { first, second in first.key == second.key }?.0
        try KeyboardError.require(repeated == nil, .mappingConflict(repeated?.source))
        let (rows, previous) = try mappings(for: ordered.lazy.map { key, source, _ in (key: key, source: source) }, in: entries)
        func differs(_ destinations: [HIDUsage], for source: HIDUsage) -> Bool { !destinations.lazy.map(\.canonical).elementsEqual(previous[source, default: []]) }
        let conflict = ordered.first { _, source, change in change.expected.map { differs($0, for: source) } ?? false }
        try KeyboardError.require(conflict == nil, .mappingConflict(conflict?.source))
        let edited = ordered.filter { _, source, change in differs(change.replacement, for: source) }
        let removed = Set(edited.lazy.flatMap { key, _, _ in rows[key, default: []] })
        let kept = entries.indices.lazy.filter { !removed.contains($0) }.map { entries[$0] }
        let replacements = try edited.lazy.flatMap { key, _, change in change.replacement.lazy.map { destination in (key, destination) } }.map { key, destination throws(KeyboardError) in
            [kIOHIDKeyboardModifierMappingSrcKey: key, kIOHIDKeyboardModifierMappingDstKey: try destination.mapping] as NSDictionary
        }
        return (edited.isEmpty ? nil : Array(chain(kept, replacements)), previous)
    }

    private static func expect(_ expected: [NSDictionary]?, _ observed: [NSDictionary]?) throws(KeyboardError) {
        switch (expected, observed) {
        case (nil, nil): ()
        case (nil, _), (_, nil): throw .mappingConflict(nil)
        case (let expected?, let observed?):
            func same(_ lhs: NSDictionary, _ rhs: NSDictionary) -> Bool { lhs === rhs || lhs == rhs && lhs.mappingSource == rhs.mappingSource && lhs.mappingDestination == rhs.mappingDestination }
            func changedSource() -> HIDUsage? {
                observed.difference(from: expected, by: same).firstNonNil { change in
                    switch change {
                    case .insert(_, let row, _), .remove(_, let row, _): row.mappingSource.flatMap(HIDUsage.init(mapping:))
                    }
                }
            }
            try KeyboardError.require(expected.elementsEqual(observed, by: same), .mappingConflict(changedSource()))
        }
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

extension NSDictionary {
    fileprivate var mappingSource: UInt64? { RegistryEntry.integer(self[kIOHIDKeyboardModifierMappingSrcKey]) }
    fileprivate var mappingDestination: UInt64? { RegistryEntry.integer(self[kIOHIDKeyboardModifierMappingDstKey]) }
}

extension HIDUsage {
    package init?(mapping: UInt64) {
        switch (UInt16(exactly: mapping >> UInt32.bitWidth), UInt16(exactly: UInt32(truncatingIfNeeded: mapping))) {
        case (let page?, let usage?): self.init(page: page, usage: usage)
        case (nil, _), (_, nil): return nil
        }
    }

    package var mapping: UInt64 { get throws(KeyboardError) { try UInt64(page) << UInt32.bitWidth | UInt64(KeyboardError.require(usage, or: .malformedMapping(self))) } }
}
