internal import Algorithms
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Desktop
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
    public enum Kind: RawRepresentable, Hashable, Sendable {
        case desktop
        case fullscreen
        case system
        case unmanaged
        case tiled
        case unknown(UInt32)

        fileprivate init(iteratorType: UInt32) {
            self =
                switch iteratorType {
                case 0: .desktop
                case 4: .fullscreen
                default: .unknown(iteratorType)
                }
        }

        public init(rawValue: UInt32) {
            self =
                switch rawValue {
                case skylight_space_desktop: .desktop
                case 1: .fullscreen
                case 2: .system
                case skylight_space_unmanaged: .unmanaged
                case 4: .tiled
                default: .unknown(rawValue)
                }
        }

        public var rawValue: UInt32 {
            switch self {
            case .desktop: skylight_space_desktop
            case .fullscreen: 1
            case .system: 2
            case .unmanaged: skylight_space_unmanaged
            case .tiled: 4
            case .unknown(let value): value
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

    public static var defaultLevel: Int32 { sls_space_default_absolute_level() }

    public let id: Tagged<Space, UInt64>
    public let kind: Kind?
    public let attributes: SpaceAttributes?
    public let name: String?
    public let owners: [pid_t]?
    public let level: Int32?
    public let displayUUID: UUID?
    public let compatibilityID: Int32?
    public let rawType: UInt32

    init(id: ID, rawType: UInt32 = 0, attributes: SpaceAttributes = []) { self.init(id: id, kind: Kind(iteratorType: rawType), attributes: attributes, rawType: rawType) }

    private init(
        id: ID, kind: Kind?, attributes: SpaceAttributes? = nil, name: String? = nil, owners: [pid_t]? = nil, level: Int32? = nil, displayUUID: UUID? = nil, compatibilityID: Int32? = nil,
        rawType: UInt32
    ) {
        (self.id, self.kind, self.attributes, self.name, self.owners, self.level, self.displayUUID, self.compatibilityID, self.rawType) = (
            id, kind, attributes, name, owners, level, displayUUID, compatibilityID, rawType
        )
    }

    public var isManaged: Bool { kind == .desktop || kind == .fullscreen }

    public var isFullscreen: Bool { kind == .fullscreen }

    public var isOrderedIn: Bool { attributes?.contains(.orderedIn) == true }

    fileprivate init(_ iterator: SLSSpaceIterator, id: ID) {
        let type = SLSSpaceIteratorGetType?(iterator)
        let attributes = (SLSSpaceIteratorGetAttributes?(iterator)).map(SpaceAttributes.init(rawValue:))
        self.init(id: id, kind: type.map(Kind.init(iteratorType:)), attributes: attributes, rawType: type ?? .max)
    }

    init(confirmed id: ID, on connection: Int32, reading fields: Fields) {
        let type = SLSSpaceGetType?(connection, id.rawValue)
        let display = fields.read(.display, (unsafe SLSCopyManagedDisplayForSpace?(connection, id.rawValue)?.takeRetainedValue()) as String?)
        self.init(
            id: id, kind: type.map(Kind.init(rawValue:)), name: fields.read(.name, copySkyLightSpaceName(connection: connection, space: id.rawValue, backend: .preferred) as String?),
            owners: fields.read(.owners, (unsafe SLSSpaceCopyOwners?(connection, id.rawValue)?.takeRetainedValue()) as? [pid_t]), level: fields.read(.level, Self.level(of: id, on: connection)),
            displayUUID: display.flatMap(ServerTransport.managedDisplayUUID), compatibilityID: fields.read(.compatibilityID, SLSSpaceGetCompatID?(connection, id.rawValue)), rawType: type ?? .max)
    }

    static func presence(of id: ID, on connection: Int32, backend: skylight_space_backend = .preferred) -> Bool? {
        read(false) { present in unsafe skyLightSpaceExists(on: connection, space: id.rawValue, backend: backend, exists: &present) }
    }

    static func membership(of window: CGWindowID, on connection: Int32, options: UInt32 = SpaceScope.all.rawValue, backend: skylight_space_backend = .preferred) -> [ID]? {
        (copySkyLightWindowSpaces(connection: connection, windows: [window].span, options: options, backend: backend) as? [UInt64])?.map { ID(rawValue: $0) }
    }

    static func level(of id: ID, on connection: Int32, backend: skylight_space_backend = .preferred) -> Int32? {
        read(Int32.zero) { level in unsafe skyLightSpaceLevel(connection: connection, space: id.rawValue, backend: backend, level: &level) }
    }

    private static func read<Value>(_ initial: Value, _ operation: (inout Value) -> CGError) -> Value? {
        var value = initial
        return switch operation(&value) {
        case .success: value
        default: nil
        }
    }

    static func identifier(_ raw: UInt64) -> ID? {
        switch raw {
        case 0: nil
        default: ID(rawValue: raw)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    // --- [QUERIES]

    public func spaces(in scope: SpaceScope = .all, reading fields: SpaceRecord.Fields = []) throws(WindowServerError) -> IdentifiedArrayOf<SpaceRecord> {
        try withQueryConnection { query throws(WindowServerError) in
            let records = try spaceIDs(query, in: scope).map { id in transport.spaceRecord(query, id, fields) }
            return IdentifiedArray(records) { first, _ in first }
        }
    }

    public func space(id: SpaceRecord.ID, reading fields: SpaceRecord.Fields = []) throws(WindowServerError) -> SpaceRecord? {
        try withQueryConnection { query throws(WindowServerError) in try spaceIDs(query, in: .all).first { $0 == id }.map { id in transport.spaceRecord(query, id, fields) } }
    }

    public func activeSpace(reading fields: SpaceRecord.Fields = []) throws(WindowServerError) -> SpaceRecord? {
        try withQueryConnection { query throws(WindowServerError) in
            try transport.activeSpace(query).flatMap { id throws(WindowServerError) in try spaceIDs(query, in: .all).first { $0 == id }.map { transport.spaceRecord(query, $0, fields) } }
        }
    }

    private func spaceIDs(_ query: Int32, in scope: SpaceScope) throws(WindowServerError) -> [SpaceRecord.ID] {
        switch transport.spaceIDs(query, scope) {
        case let ids?: ids
        case nil: throw .unanswered
        }
    }

    public func spaceMembership(of windowID: CGWindowID, in scope: SpaceScope = .all) -> [SpaceRecord.ID]? {
        switch windowID {
        case kCGNullWindowID: nil
        default: try? withQueryConnection { query in transport.windowSpaces(query, windowID, scope.rawValue) }
        }
    }

    // --- [PROPERTIES]

    public func spaceValues(for id: SpaceRecord.ID) throws(WindowServerError) -> [String: Any] {
        try withQueryConnection { _ throws(WindowServerError) in
            switch unsafe SLSSpaceCopyValues {
            case let copy?:
                switch (unsafe copy(sharedConnectionID, id.rawValue)?.takeRetainedValue()) as? [String: Any] {
                case let values?: values
                case nil: throw .unanswered
                }
            case nil: throw .init(CGError.notImplemented)
            }
        }
    }

    private func changeSpace<Value>(_ id: SpaceRecord.ID, _ submit: () throws(WindowServerError) -> Value) throws(WindowServerError) -> Value {
        try withQueryConnection { query throws(WindowServerError) in
            _ = try transport.spacesForChange([id], on: query)
            try WindowServerError.checkCancellation()
            return try submit()
        }
    }

    public func setSpaceValues(_ values: [String: Any], for id: SpaceRecord.ID) throws(WindowServerError) {
        try changeSpace(id) { () throws(WindowServerError) in try SpaceChange.checkSubmission(SLSSpaceSetValues?(sharedConnectionID, id.rawValue, values as CFDictionary) ?? .notImplemented) }
    }

    public func removeSpaceValues(forKeys keys: [String], from id: SpaceRecord.ID) throws(WindowServerError) {
        try changeSpace(id) { () throws(WindowServerError) in try SpaceChange.checkSubmission(SLSSpaceRemoveValuesForKeys?(sharedConnectionID, id.rawValue, keys as CFArray) ?? .notImplemented) }
    }

    public func setSpaceKind(_ kind: SpaceRecord.Kind, for id: SpaceRecord.ID) throws(WindowServerError) {
        let read = try changeSpace(id) { () throws(WindowServerError) in
            switch (SLSSpaceSetType, SLSSpaceGetType) {
            case (let set?, let read?):
                set(sharedConnectionID, id.rawValue, kind.rawValue)
                return read
            default: throw .init(CGError.notImplemented)
            }
        }
        try SpaceChange.wait { read(sharedConnectionID, id.rawValue) == kind.rawValue && SpaceRecord.presence(of: id, on: sharedConnectionID) == true }
    }

    public func setSpaceLevel(_ level: Int32, for id: SpaceRecord.ID) throws(WindowServerError) {
        try changeSpace(id) { () throws(WindowServerError) in
            switch SLSSpaceSetAbsoluteLevel {
            case let set?: set(sharedConnectionID, id.rawValue, level)
            case nil: throw .init(CGError.notImplemented)
            }
        }
        try SpaceChange.wait { SpaceRecord.level(of: id, on: sharedConnectionID) == level && SpaceRecord.presence(of: id, on: sharedConnectionID) == true }
    }
}

extension ServerTransport {
    static let mainDisplayIdentifier = (skylight_main_display_identifier() as String?) ?? "Main"

    static func managedDisplayUUID(_ identifier: String) -> UUID? {
        switch identifier {
        case mainDisplayIdentifier: Display.ID.main.uuid
        default: UUID(uuidString: identifier)
        }
    }

    static func spaceRecords(_ iterator: SLSSpaceIterator?) -> [SpaceRecord]? {
        switch (SLSSpaceIteratorAdvance, SLSSpaceIteratorGetSpaceID, iterator) {
        case (let advance?, let identify?, let iterator?):
            sequence(state: iterator) { space in
                switch advance(space) {
                case true: space
                case false: nil
                }
            }.compactMap { space in SpaceRecord.identifier(identify(space)).map { SpaceRecord(space, id: $0) } }
        default: nil
        }
    }

    static func querySpaceIDs(on connection: Int32, in scope: SpaceScope) -> [SpaceRecord.ID]? {
        (copySkyLightSpaces(connection: connection, options: scope.rawValue, backend: .preferred) as? [UInt64])?.compactMap(SpaceRecord.identifier)
    }

    func spacesForChange(_ ids: Set<SpaceRecord.ID>, on query: Int32) throws(WindowServerError) -> [SpaceRecord.ID: SpaceRecord] {
        try WindowServerError.checkCancellation()
        switch ids {
        case []: return [:]
        case _ where ids.contains(0): throw .refused
        default: break
        }
        let managed = managedDisplays(query).flatMap(\.spaces).filter { ids.contains($0.id) && $0.isManaged }.keyed(by: \.id) { _, first, _ in first }
        let remaining = ids.subtracting(managed.keys)
        switch remaining {
        case []: return managed
        default:
            let present = spaceIDs(query, .all).map { Set($0) }
            let others = try remaining.map { id throws(WindowServerError) in
                switch present?.contains(id) {
                case nil: throw .unanswered
                case false?: throw .absent
                case true?:
                    let record = spaceRecord(query, id, [])
                    return switch record.kind {
                    case nil: throw .unanswered
                    case .unknown?: throw .refused
                    default: record
                    }
                }
            }
            return managed.merging(others.keyed(by: \.id)) { first, _ in first }
        }
    }
}
