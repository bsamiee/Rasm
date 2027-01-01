internal import Algorithms
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
public import IdentifiedCollections
internal import MacOSSPI
internal import MemberwiseInit
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SpaceScope: OptionSet, Hashable, Sendable {
    public static let current = Self(rawValue: skylight_space_scope_current)
    public static let other = Self(rawValue: skylight_space_scope_other)
    public static let user = Self(rawValue: skylight_space_scope_user)
    public static let system = Self(rawValue: skylight_space_scope_system)
    public static let visible = Self(rawValue: skylight_space_scope_visible)
    public static let currentUserSpaces: Self = [.current, .user]
    public static let otherUserSpaces: Self = [.other, .user]
    public static let userSpaces: Self = [.current, .other, .user]
    public static let all = Self(rawValue: skylight_space_scope_all)
    public static let visibleUserSpaces = userSpaces.union(.visible)

    public let rawValue: UInt32
}

@MemberwiseInit(.public) public struct SpaceAttributes: OptionSet, Hashable, Sendable {
    public static let orderedIn = Self(rawValue: 1 << 0)

    public let rawValue: UInt64
}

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
            case (_, skylight_space_desktop): .desktop
            case (_, skylight_managed_space_fullscreen): .fullscreen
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

        public init(rawValue: UInt32) {
            self =
                switch rawValue {
                case skylight_space_desktop: .desktop
                case skylight_space_fullscreen: .fullscreen
                case skylight_space_system: .system
                case skylight_space_unmanaged: .unmanaged
                case skylight_space_tiled: .tiled
                default: .unknown(rawValue)
                }
        }

        public var rawValue: UInt32 {
            switch self {
            case .desktop: skylight_space_desktop
            case .fullscreen: skylight_space_fullscreen
            case .system: skylight_space_system
            case .unmanaged: skylight_space_unmanaged
            case .tiled: skylight_space_tiled
            case .unknown(let value, _): value
            }
        }

        var directCode: UInt32 {
            get throws(WindowServerError) {
                try WindowServerError.require(Self(rawValue: rawValue) == self, .refused)
                return rawValue
            }
        }

        fileprivate var name: String {
            switch self {
            case .desktop: "desktop"
            case .fullscreen: "fullscreen"
            case .system: "system"
            case .unmanaged: "unmanaged"
            case .tiled: "tiled"
            case .unknown: "unknown"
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
    public let attributes: SpaceAttributes?
    public private(set) var name: String?
    public private(set) var owners: [pid_t]?
    public private(set) var level: Int32?
    public private(set) var displayUUID: UUID?
    public private(set) var compatibilityID: Int32?

    init(id: ID, type: TypeCode?, attributes: SpaceAttributes? = nil) { (self.id, self.type, self.attributes) = (id, type, attributes) }

    init(confirmed id: ID, on connection: Int32, reading fields: Fields) {
        let display = fields.read(.display, (unsafe SLSCopyManagedDisplayForSpace?(connection, id.rawValue)?.takeRetainedValue()) as String?)
        self.init(id: id, type: Self.directType(of: id, on: connection))
        name = fields.read(.name, copySkyLightSpaceName(connection: connection, space: id.rawValue, backend: .preferred) as String?)
        owners = fields.read(.owners, Self.integers(unsafe SLSSpaceCopyOwners?(connection, id.rawValue)?.takeRetainedValue()))
        level = fields.read(.level, Self.level(of: id, on: connection))
        displayUUID = display.flatMap(ServerTransport.managedDisplayUUID)
        compatibilityID = fields.read(.compatibilityID, SLSSpaceGetCompatID?(connection, id.rawValue))
    }

    fileprivate init(_ iterator: SLSSpaceIterator, id: ID) {
        self.init(
            id: id, type: (SLSSpaceIteratorGetType?(iterator)).map { TypeCode(source: .iterator, code: $0) },
            attributes: (SLSSpaceIteratorGetAttributes?(iterator)).map(SpaceAttributes.init(rawValue:)))
    }

    public static var defaultLevel: Int32 { sls_space_default_absolute_level() }

    public var kind: Kind? { type?.kind }
    public var rawType: UInt32? { type?.code }
    public var isManaged: Bool { kind == .desktop || kind == .fullscreen }
    public var isFullscreen: Bool { kind == .fullscreen }
    public var isOrderedIn: Bool { attributes?.contains(.orderedIn) == true }

    static func directType(of id: ID, on connection: Int32) -> TypeCode? { (SLSSpaceGetType?(connection, id.rawValue)).map { TypeCode(source: .direct, code: $0) } }

    static func level(of id: ID, on connection: Int32, backend: skylight_space_backend = .preferred) -> Int32? {
        var level: Int32 = 0
        return unsafe skyLightSpaceLevel(connection: connection, space: id.rawValue, backend: backend, level: &level) ? level : nil
    }

    static func presence(of id: ID, on connection: Int32, backend: skylight_space_backend = .preferred) -> Bool? { listed(on: connection, backend: backend)?.contains(id) }

    static func listed(in scope: SpaceScope = .all, on connection: Int32, backend: skylight_space_backend = .preferred) -> [ID]? {
        identifiers(copySkyLightSpaces(connection: connection, options: scope.rawValue, backend: backend))
    }

    static func membership(of window: CGWindowID, in scope: SpaceScope = .all, on connection: Int32, backend: skylight_space_backend = .preferred) -> [ID]? {
        identifiers(copySkyLightSpaces(connection: connection, windows: Span(ofOne: window), options: scope.rawValue, backend: backend))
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

extension ServerConnection {

    // --- [QUERIES]

    public func spaces(in scope: SpaceScope = .all, reading fields: SpaceRecord.Fields = []) throws(WindowServerError) -> IdentifiedArrayOf<SpaceRecord> {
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

    public func spaceMembership(of windowID: CGWindowID, in scope: SpaceScope = .all) -> [SpaceRecord.ID]? {
        try? withQueryConnection { query in windowID == kCGNullWindowID ? nil : transport.windowSpaces(query, windowID, scope) }
    }

    public func spaceValues(for id: SpaceRecord.ID) throws(WindowServerError) -> [String: Any] {
        try requireOpen()
        try unsafe WindowServerError.require(SLSSpaceCopyValues != nil, .init(CGError.notImplemented))
        return try WindowServerError.require((unsafe SLSSpaceCopyValues?(sharedConnectionID, id.rawValue)?.takeRetainedValue()) as? [String: Any], or: .unanswered)
    }

    private func listedSpace(_ id: SpaceRecord.ID, on query: Int32, reading fields: SpaceRecord.Fields) throws(WindowServerError) -> SpaceRecord? {
        try WindowServerError.require(transport.spaceIDs(query, .all), or: .unanswered).contains(id) ? transport.spaceRecord(query, id, fields) : nil
    }

    // --- [MUTATIONS]

    public func setSpaceValues(_ values: [String: Any], for id: SpaceRecord.ID) throws(WindowServerError) {
        try changeSpace(id) { () throws(WindowServerError) in try WindowServerError.checkSubmission(SLSSpaceSetValues?(sharedConnectionID, id.rawValue, values as CFDictionary) ?? .notImplemented) }
    }

    public func removeSpaceValues(forKeys keys: [String], from id: SpaceRecord.ID) throws(WindowServerError) {
        try changeSpace(id) { () throws(WindowServerError) in try WindowServerError.checkSubmission(SLSSpaceRemoveValuesForKeys?(sharedConnectionID, id.rawValue, keys as CFArray) ?? .notImplemented) }
    }

    public func setSpaceKind(
        _ kind: SpaceRecord.Kind, for id: SpaceRecord.ID, settlingWithin timeout: Duration = .milliseconds(250), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        let (connection, code) = (sharedConnectionID, try kind.directCode)
        try changeSpace(id) { () throws(WindowServerError) in
            try WindowServerError.require(SLSSpaceGetType != nil, .init(CGError.notImplemented))
            try WindowServerError.require(SLSSpaceSetType?(connection, id.rawValue, code), or: .init(CGError.notImplemented))
        }
        try await clock.confirm(within: timeout) { SpaceRecord.directType(of: id, on: connection)?.code == code && SpaceRecord.presence(of: id, on: connection) == true }
    }

    public func setSpaceLevel(
        _ level: Int32, for id: SpaceRecord.ID, settlingWithin timeout: Duration = .milliseconds(250), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) {
        let connection = sharedConnectionID
        try changeSpace(id) { () throws(WindowServerError) in
            try WindowServerError.require(SpaceRecord.level(of: id, on: connection) != nil, .unanswered)
            try WindowServerError.require(SLSSpaceSetAbsoluteLevel?(connection, id.rawValue, level), or: .init(CGError.notImplemented))
        }
        try await clock.confirm(within: timeout) { SpaceRecord.level(of: id, on: connection) == level && SpaceRecord.presence(of: id, on: connection) == true }
    }

    private func changeSpace(_ id: SpaceRecord.ID, _ submit: () throws(WindowServerError) -> Void) throws(WindowServerError) {
        try withQueryConnection { query throws(WindowServerError) in
            try transport.spacesForChange([id], on: query)
            try WindowServerError.checkCancellation()
            try submit()
        }
    }
}

extension ServerTransport {
    static let mainDisplayIdentifier = (skylight_main_display_identifier() as String?) ?? "Main"

    static func managedDisplayUUID(_ identifier: String) -> UUID? { identifier == mainDisplayIdentifier ? Display.ID.main.uuid : UUID(uuidString: identifier) }

    static func spaceRecords(_ iterator: SLSSpaceIterator?) -> [SpaceRecord]? {
        switch (SLSSpaceIteratorAdvance, SLSSpaceIteratorGetSpaceID, iterator) {
        case (let advance?, let identify?, let iterator?):
            sequence(state: iterator) { advance($0) ? $0 : nil }.compactMap { space in SpaceRecord.identifier(identify(space)).map { SpaceRecord(space, id: $0) } }
        default: nil
        }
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
