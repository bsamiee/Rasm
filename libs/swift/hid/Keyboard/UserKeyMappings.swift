internal import Algorithms
public import Concurrency
internal import CoreFoundation
public import CoreHID
public import Encoding
internal import Foundation
public import HIDDevices
internal import Host
internal import IOKit.hid
internal import IOKit.hidsystem
internal import MemberwiseInit
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public enum UserKeyMappings: Hashable, Sendable {
    case allKeyboards
    case keyboard(UInt64)

    @MemberwiseInit(.public) public struct Policy: Codable, Equatable, Sendable {
        private enum CodingKeys: CodingKey {
            case source
            case destination
        }

        public var source: HIDUsage
        public var destination: HIDUsage

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let usage = { (key: CodingKeys) throws(any Error) in
                let value = try fields.decode(UInt64.self, forKey: key)
                return try DecodingError.require(HIDUsage(mapping: value), or: .dataCorruptedError(forKey: key, in: fields, debugDescription: "Expected a HID usage page and usage"))
            }
            (source, destination) = try (usage(.source), usage(.destination))
        }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(source.mapping, forKey: .source)
            try fields.encode(destination.mapping, forKey: .destination)
        }
    }

    @MemberwiseInit(.public) public struct Claim: Codable, Hashable, Sendable {
        public enum Stage: Codable, Hashable, Sendable {
            case installing(UInt64, replacing: UInt64?)
            case submitted(UInt64)
            case restoring(UInt64)
        }

        public let source: UInt64
        public var stage: Stage
        public let previous: [UInt64]

        fileprivate var destination: UInt64 {
            switch stage {
            case .installing(let value, _), .submitted(let value), .restoring(let value): value
            }
        }

        fileprivate func at(_ stage: Stage) -> Self { Self(source: source, stage: stage, previous: previous) }
        fileprivate func isRestored(to live: [UInt64]) -> Bool { stage == .restoring(destination) && live == previous }

        fileprivate func submitted(isConfirmed: Bool) -> Self? {
            switch stage {
            case .restoring: isConfirmed ? nil : self
            case .installing, .submitted: at(.submitted(destination))
            }
        }
    }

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

    public static func arrivals() async -> some AsyncSequence<Void, DeviceError> & Sendable { await arrivals(from: discovery()) }

    public static func discovery(including additional: [HIDUsage] = []) async -> HIDDiscovery {
        await HIDDiscovery(matching: (usages.map(HIDUsage.genericDesktop) + additional).flatMap { usage in [.init(primaryUsage: usage), .init(deviceUsages: [usage])] })
    }

    static func arrivals(from discovery: HIDDiscovery) -> some AsyncSequence<Void, DeviceError> & Sendable {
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

    // --- [OWNERSHIP]

    @MainActor public final class Controller<Failure: AggregateError & CancellableError & ClassifyingError> {
        private enum Standing: Equatable {
            case expected([UInt64])
            case displaced
        }

        private struct Assessment {
            let owned: Claim?
            let intent: Claim?
            let standing: Standing?
            let isDisplaced: Bool
            private let live: [UInt64]

            init(of source: UInt64, claimed: Claim?, reading live: [UInt64], installing destination: UInt64?, after known: Standing?) {
                let unsettled = claimed.flatMap { claim in claim.isRestored(to: live) ? nil : claim }
                let isLost = unsettled.map { claim in live != [claim.destination] } == true
                let owned = isLost ? nil : unsettled
                let held = isLost ? Standing.displaced : claimed.map { claim in Standing.expected(claim.previous) } ?? known
                let isRefused: Bool =
                    switch (destination, owned, held) {
                    case (_?, nil, .displaced?): true
                    case (_?, nil, .expected(let values)?): values != live
                    case (nil, _, _), (_?, _?, _), (_?, nil, nil): false
                    }
                (self.live, self.owned) = (live, owned)
                isDisplaced = isLost || isRefused && held != .displaced
                standing = isRefused ? .displaced : held ?? destination.map { _ in Standing.expected(live) }
                intent =
                    switch (destination, owned) {
                    case _ where isRefused: nil
                    case (let destination?, _) where live == [destination]: owned?.at(.submitted(destination))
                    case (let destination?, let claim) where claim?.previous != [destination]:
                        Claim(source: source, stage: .installing(destination, replacing: claim?.destination), previous: claim?.previous ?? live)
                    case (_, let claim): claim.map { claim in claim.at(.restoring(claim.destination)) }
                    }
            }

            func change() throws(KeyboardError) -> (HIDUsage, Change)? {
                let written: (UInt64, [UInt64])? =
                    switch (intent, intent?.stage) {
                    case (let entry?, .installing(let destination, _)): (entry.source, [destination])
                    case (let entry?, .restoring): (entry.source, entry.previous)
                    default: nil
                    }
                return try written.map { source, replacement throws(KeyboardError) -> (HIDUsage, Change) in
                    try (Self.usage(source), Change(expected: live.map(Self.usage), replacement: replacement.map(Self.usage)))
                }
            }

            static func usage(_ value: UInt64) throws(KeyboardError) -> HIDUsage { try KeyboardError.require(HIDUsage(mapping: value), or: .malformedMapping(nil)) }
        }

        private struct Edit {
            let sources: [Assessment]
            let changes: [HIDUsage: Change]
            let allowingUnset: Bool
            let hasReadings: Bool
            let standing: [UInt64: Standing]
        }

        private let read: @MainActor (Set<HIDUsage>) throws(KeyboardError) -> [HIDUsage: [HIDUsage]]?
        private let write: @MainActor ([HIDUsage: Change], Bool, () throws(KeyboardError) -> Void) throws(KeyboardError) -> Void
        private let pending: @MainActor () throws(Failure) -> [Claim]
        private let record: @MainActor ([Claim], Bool) throws(Failure) -> Void
        private var policy: Policy?
        private var standing: [UInt64: Standing] = [:]
        private var hasReadings = false
        private var isServicePresent = true

        public init(
            read: @escaping @MainActor (Set<HIDUsage>) throws(KeyboardError) -> [HIDUsage: [HIDUsage]]?,
            write: @escaping @MainActor ([HIDUsage: Change], Bool, () throws(KeyboardError) -> Void) throws(KeyboardError) -> Void, pending: @escaping @MainActor () throws(Failure) -> [Claim],
            record: @escaping @MainActor ([Claim], Bool) throws(Failure) -> Void
        ) { (self.read, self.write, self.pending, self.record) = (read, write, pending, record) }

        public convenience init(_ scope: UserKeyMappings, pending: @escaping @MainActor () throws(Failure) -> [Claim], record: @escaping @MainActor ([Claim], Bool) throws(Failure) -> Void) {
            self.init(
                read: scope.observedDestinations(of:), write: { changes, unset, current throws(KeyboardError) in try scope.apply(changes, allowingUnset: unset, beforeWrite: current) },
                pending: pending, record: record)
        }

        public func setServicePresent(_ isPresent: Bool) throws(Failure) -> Bool {
            let wasPresent = exchange(&isServicePresent, with: isPresent)
            switch (wasPresent, isPresent) {
            case (true, false):
                (hasReadings, standing) = (false, [:])
                try record([], false)
                return true
            case (_, _): return false
            }
        }

        public func restore() -> Failure? { withTaskCancellationShield { Failure.failure { () throws(Failure) in _ = try remap(policy, onConsole: false) } } }

        public func remap(_ desired: Policy?, onConsole: Bool, unwinding: Bool = false, compensating: Bool = false, whileCurrent isCurrent: () -> Bool = { true }) throws(Failure) -> Bool {
            func interruption() -> Failure? { Task.isCancelled ? .cancelled : isCurrent() ? nil : Failure(KeyboardError.mappingUnavailable) }
            try interruption()?.raise()
            let claims = try pending()
            let edit = try Failure.catching { try self.edit(toward: desired, onConsole: onConsole, compensating: compensating, claims: claims) }
            let intent = edit.sources.compactMap(\.intent)
            try record(intent, !edit.changes.isEmpty)
            let replace = edit.changes.isEmpty ? nil : write
            let refusal = KeyboardError.failure { () throws(KeyboardError) in
                try replace?(edit.changes, edit.allowingUnset) { () throws(KeyboardError) in try KeyboardError.require(!Task.isCancelled && isCurrent(), .mappingUnavailable) }
            }
            let submitted =
                switch refusal {
                case nil: !edit.changes.isEmpty
                case .mappingReadback(let previous, _): edit.changes.allSatisfy { source, change in previous[source] == change.expected }
                default: false
                }
            let retained = submitted ? intent.compactMap { entry in entry.submitted(isConfirmed: refusal == nil) } : edit.changes.isEmpty ? intent : edit.sources.compactMap(\.owned)
            let unrecorded = Failure.failure { () throws(Failure) in try record(retained, false) }
            let ending = interruption()
            let cause: Failure? =
                switch (refusal, ending) {
                case (nil, _), (.mappingUnavailable?, _?): nil
                case (let refusal?, _): Failure(refusal)
                }
            let accepted = refusal == nil && ending == nil || submitted
            (hasReadings, standing) = accepted ? (edit.hasReadings, edit.standing) : (hasReadings, standing)
            switch Failure([cause, ending, unrecorded]) {
            case nil:
                policy = desired
                return !edit.changes.isEmpty || edit.sources.contains(where: \.isDisplaced)
            case let failure? where unwinding && submitted:
                throw failure.adding([withTaskCancellationShield { Failure.failure { () throws(Failure) in _ = try remap(policy, onConsole: onConsole, compensating: true, whileCurrent: isCurrent) } }]
                )
            case let failure?: throw failure
            }
        }

        private func edit(toward desired: Policy?, onConsole: Bool, compensating: Bool, claims: [Claim]) throws(KeyboardError) -> Edit {
            let target = try desired.map { policy throws(KeyboardError) in (source: try policy.source.mapping, destination: try policy.destination.mapping) }
            let active = onConsole && isServicePresent ? target : nil
            let sources = OrderedSet(claims.map(\.source) + [active?.source].compactMap(\.self))
            let property = try sources.isEmpty ? [:] : read(Set(sources.map(Assessment.usage)))
            let allowingUnset = property == nil && !hasReadings && claims.isEmpty && !compensating
            let readings: [HIDUsage: [HIDUsage]]? = allowingUnset ? [:] : property
            let observed = try KeyboardError.require(readings, or: .mappingUnavailable)
            let live = Dictionary(
                uniqueKeysWithValues: try observed.map { source, destinations throws(KeyboardError) -> (UInt64, [UInt64]) in
                    (try source.mapping, try destinations.map { destination throws(KeyboardError) in try destination.mapping })
                })
            let known = compensating || desired == policy ? standing : standing.filter { source, _ in source != target?.source }
            let claimed = Dictionary(claims.map { ($0.source, $0) }, uniquingKeysWith: { first, _ in first })
            let assessed = sources.map { source in
                Assessment(of: source, claimed: claimed[source], reading: live[source, default: []], installing: source == active?.source ? active?.destination : nil, after: known[source])
            }
            let changes = try assessed.map { assessment throws(KeyboardError) -> (HIDUsage, Change)? in try assessment.change() }
            let next = known.merging(zip(sources, assessed).compactMap { source, assessment in assessment.standing.map { standing in (source, standing) } }) { _, latest in latest }
            return Edit(
                sources: assessed, changes: Dictionary(uniqueKeysWithValues: changes.compactMap(\.self)), allowingUnset: allowingUnset, hasReadings: hasReadings || property != nil && !sources.isEmpty,
                standing: next)
        }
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
        case (nil, nil): return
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
