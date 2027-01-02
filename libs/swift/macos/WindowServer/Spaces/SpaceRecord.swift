internal import Algorithms
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
public import IdentifiedCollections
public import MacOSSPI
internal import MemberwiseInit
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct SpaceRecord: Hashable, Sendable, Identifiable {
    @MemberwiseInit(.public) public struct TypeCode: Hashable, Sendable, Encodable {
        public enum Source: String, Hashable, Sendable, Encodable {
            case iterator
            case dictionary
            case direct
        }

        private enum CodingKeys: CodingKey { case source, code, kind }

        public let source: Source
        public let code: UInt32

        public var kind: Kind {
            switch (source, code) {
            case (.direct, _): Kind(rawValue: code)
            case (_, CGSManagedSpaceType.user.rawValue): .desktop
            case (_, CGSManagedSpaceType.fullscreen.rawValue): .fullscreen
            default: .unknown(code, source: source)
            }
        }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(source, forKey: .source)
            try container.encode(code, forKey: .code)
            try container.encode(kind.name, forKey: .kind)
        }
    }

    public enum Kind: Hashable, Sendable {
        case desktop
        case fullscreen
        case system
        case unmanaged
        case tiled
        case unknown(UInt32, source: TypeCode.Source = .direct)

        private static let known: [Self] = [.desktop, .fullscreen, .system, .unmanaged, .tiled]

        public init(rawValue: UInt32) { self = Self.known.first { $0.rawValue == rawValue } ?? .unknown(rawValue) }

        public var rawValue: UInt32 { native.type.rawValue }
        fileprivate var name: String { native.name }

        private var native: (type: CGSSpaceType, name: String) {
            switch self {
            case .desktop: (.user, "desktop")
            case .fullscreen: (.fullscreen, "fullscreen")
            case .system: (.system, "system")
            case .unmanaged: (.unmanaged, "unmanaged")
            case .tiled: (.tiled, "tiled")
            case .unknown(let code, _): (CGSSpaceType(rawValue: code), "unknown")
            }
        }

        var directType: CGSSpaceType {
            get throws(WindowServerError) {
                try WindowServerError.require(Self(rawValue: rawValue) == self, .refused)
                return native.type
            }
        }
    }

    @MemberwiseInit(.public) public struct Fields: OptionSet, Hashable, Sendable {
        public static let name = Self(rawValue: 1 << 0)
        public static let owners = Self(rawValue: 1 << 1)
        public static let level = Self(rawValue: 1 << 2)
        public static let display = Self(rawValue: 1 << 3)
        public static let compatibilityID = Self(rawValue: 1 << 4)
        public static let all: Self = [.name, .owners, .level, .display, .compatibilityID]

        public let rawValue: UInt8
    }

    public let id: Tagged<Space, UInt64>
    public internal(set) var type: TypeCode?
    public let attributes: SLSSpaceAttributes?
    public private(set) var name: String?
    public private(set) var owners: [pid_t]?
    public private(set) var level: Int32?
    public private(set) var displayUUID: UUID?
    public private(set) var compatibilityID: Int32?

    init(id: ID, type: TypeCode?, attributes: SLSSpaceAttributes? = nil) { (self.id, self.type, self.attributes) = (id, type, attributes) }

    init(confirmed id: ID, on connection: Int32, reading fields: Fields) {
        let native = SLSConnectionID(connection)
        let display = fields.read(.display, native.copyManagedDisplayForSpace(id.rawValue) as String?)
        self.init(id: id, type: Self.directType(of: id, on: connection))
        name = fields.read(.name, native.spaceCopyName(id.rawValue, backend: .preferred) as String?)
        owners = fields.read(.owners, Self.integers(native.spaceCopyOwners(id.rawValue)))
        level = fields.read(.level, Self.level(of: id, on: connection))
        displayUUID = display.flatMap(ServerTransport.managedDisplayUUID)
        compatibilityID = fields.read(.compatibilityID, Self.read(Int32.zero) { unsafe native.spaceGetCompatID(id.rawValue, &$0) == .success })
    }

    fileprivate init(_ iterator: SLSSpaceIterator, id: ID) { self.init(id: id, type: TypeCode(source: .iterator, code: iterator.type.rawValue), attributes: iterator.attributes) }

    public static var defaultLevel: Int32 { SLSSpaceAbsoluteLevelDefault() }

    public var kind: Kind? { type?.kind }
    public var isManaged: Bool { kind == .desktop || kind == .fullscreen || kind == .tiled }
    public var isFullscreen: Bool { kind == .fullscreen }
    public var isOrderedIn: Bool { attributes?.contains(.orderedIn) == true }

    static func directType(of id: ID, on connection: Int32) -> TypeCode? {
        read(CGSSpaceType.user) { unsafe SLSConnectionID(connection).spaceGetType(id.rawValue, &$0) == .success }.map { TypeCode(source: .direct, code: $0.rawValue) }
    }

    static func level(of id: ID, on connection: Int32, backend: skylight_space_backend = .preferred) -> Int32? {
        read(Int32.zero) { unsafe SLSConnectionID(connection).spaceGetAbsoluteLevel(id.rawValue, backend: backend, &$0) }
    }

    private static func read<Value>(_ initial: Value, _ query: (inout Value) -> Bool) -> Value? {
        var value = initial
        return query(&value) ? value : nil
    }

    static func presence(of id: ID, on connection: Int32, backend: skylight_space_backend = .preferred) -> Bool? { listed(on: connection, backend: backend)?.contains(id) }

    static func listed(in scope: CGSSpaceMask = .all, on connection: Int32, backend: skylight_space_backend = .preferred) -> [ID]? {
        identifiers(SLSConnectionID(connection).copySpaces(options: scope, backend: backend))
    }

    static func membership(of window: CGWindowID, in scope: CGSSpaceMask = .all, on connection: Int32, backend: skylight_space_backend = .preferred) -> [ID]? {
        identifiers(SLSConnectionID(connection).copySpacesForWindows(Span(ofOne: window), options: scope, backend: backend))
    }

    static func identifier(_ raw: UInt64) -> ID? { raw == 0 ? nil : ID(rawValue: raw) }

    private static func integers<Value: FixedWidthInteger>(_ list: CFArray?) -> [Value]? {
        (list as? [NSNumber]).flatMap { numbers in
            let values: [Value] = numbers.compactMap { ServerTransport.integer($0) }
            return values.count == numbers.count ? values : nil
        }
    }

    private static func identifiers(_ list: CFArray?) -> [ID]? { integers(list).flatMap { raw in raw.contains(0) ? nil : raw.map { ID(rawValue: $0) } } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SLSSpaceAttributes: @retroactive Hashable {}

extension CGSSpaceMask { public static let all: Self = [.current, .other, .user, .system] }

extension ServerConnection {
    // --- [QUERIES]

    public func spaces(in scope: CGSSpaceMask = .all, reading fields: SpaceRecord.Fields = []) throws(WindowServerError) -> IdentifiedArrayOf<SpaceRecord> {
        try withQueryConnection { query throws(WindowServerError) in
            let ids = try WindowServerError.require(transport.spaceIDs(query, scope), or: .unanswered)
            return IdentifiedArray(ids.lazy.uniqued().map { [transport] id in transport.spaceRecord(query, id, fields) }) { first, _ in first }
        }
    }

    public func space(id: SpaceRecord.ID, reading fields: SpaceRecord.Fields = []) throws(WindowServerError) -> SpaceRecord? {
        try withQueryConnection { query throws(WindowServerError) in try listedSpace(id, on: query, reading: fields) }
    }

    public func activeSpace(reading fields: SpaceRecord.Fields = []) throws(WindowServerError) -> SpaceRecord? {
        try withQueryConnection { query throws(WindowServerError) in try transport.activeSpace(query).flatMap { id throws(WindowServerError) in try listedSpace(id, on: query, reading: fields) } }
    }

    public func spaceMembership(of windows: some Sequence<CGWindowID>, in scope: CGSSpaceMask = .all) throws(WindowServerError) -> [CGWindowID: [SpaceRecord.ID]] {
        try withQueryConnection { query throws(WindowServerError) in
            let ids = windows.uniqued().filter { $0 != kCGNullWindowID }
            let pairs = try ids.map { window throws(WindowServerError) in (window, try WindowServerError.require(transport.windowSpaces(query, window, scope), or: .unanswered)) }
            return Dictionary(uniqueKeysWithValues: pairs)
        }
    }

    public func spaceValues(for id: SpaceRecord.ID) throws(WindowServerError) -> [String: Any] {
        try requireOpen()
        return try WindowServerError.require(SLSConnectionID(sharedConnectionID).spaceCopyValues(id.rawValue) as? [String: Any], or: .unanswered)
    }

    private func listedSpace(_ id: SpaceRecord.ID, on query: Int32, reading fields: SpaceRecord.Fields) throws(WindowServerError) -> SpaceRecord? {
        try WindowServerError.require(transport.spaceIDs(query, .all), or: .unanswered).contains(id) ? transport.spaceRecord(query, id, fields) : nil
    }

    // --- [MUTATIONS]

    public enum SpaceUpdate: ~Sendable {
        case kind(SpaceRecord.Kind)
        case level(Int32)
        case values([String: Any])
        case removing(keys: [String])
    }

    public func updateSpace(
        _ id: SpaceRecord.ID, _ update: SpaceUpdate, settlingWithin timeout: Duration = .milliseconds(250), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        let connection = sharedConnectionID
        let matches = try withQueryConnection { query throws(WindowServerError) -> @Sendable () -> Bool in
            try transport.spacesForChange([id], on: query)
            try WindowServerError.checkCancellation()
            let server = SLSConnectionID(connection)
            switch update {
            case .kind(let kind):
                let type = try kind.directType
                try WindowServerError.require(SpaceRecord.directType(of: id, on: connection) != nil, .unanswered)
                try WindowServerError.check(server.spaceSetType(id.rawValue, type))
                return { SpaceRecord.directType(of: id, on: connection)?.code == type.rawValue }
            case .level(let level):
                try WindowServerError.require(SpaceRecord.level(of: id, on: connection) != nil, .unanswered)
                try WindowServerError.check(server.spaceSetAbsoluteLevel(id.rawValue, level))
                return { SpaceRecord.level(of: id, on: connection) == level }
            case .values(let values):
                try WindowServerError.checkSubmission(server.spaceSetValues(id.rawValue, values as CFDictionary))
                return { true }
            case .removing(let keys):
                try WindowServerError.checkSubmission(server.spaceRemoveValuesForKeys(id.rawValue, keys as CFArray))
                return { true }
            }
        }
        try await clock.confirm(within: timeout) { matches() && SpaceRecord.presence(of: id, on: connection) == true }
    }
}

extension ServerTransport {
    static let mainDisplayIdentifier = kCGSPackagesMainDisplayIdentifier

    static func managedDisplayUUID(_ identifier: String) -> UUID? { identifier == mainDisplayIdentifier ? Display.ID.main.uuid : UUID(uuidString: identifier) }

    static func spaceRecords(_ iterator: SLSSpaceIterator) -> [SpaceRecord] {
        sequence(state: iterator) { $0.advance() ? $0 : nil }.compactMap { space in SpaceRecord.identifier(space.spaceID).map { SpaceRecord(space, id: $0) } }
    }

    @discardableResult func spacesForChange(_ ids: Set<SpaceRecord.ID>, on query: Int32) throws(WindowServerError) -> [SpaceRecord.ID: SpaceRecord] {
        try WindowServerError.checkCancellation()
        try WindowServerError.require(!ids.contains(0), .refused)
        let displays = ids.isEmpty ? [] : managedDisplays(query)
        let managed = displays.lazy.flatMap(\.spaces).filter { ids.contains($0.id) && $0.isManaged }.keyed(by: \.id) { _, first, _ in first }
        let remaining = ids.subtracting(managed.keys)
        let present = try Set(WindowServerError.require(remaining.isEmpty ? [] : spaceIDs(query, .all), or: .unanswered))
        try WindowServerError.require(remaining.isSubset(of: present), .absent)
        let others = try remaining.map { id throws(WindowServerError) in
            let record = spaceRecord(query, id, [])
            switch record.kind {
            case nil: throw .unanswered
            case .unknown?: throw .refused
            case .some: return record
            }
        }
        return managed.merging(others.lazy.map { ($0.id, $0) }) { first, _ in first }
    }
}
