internal import Algorithms
public import CasePaths
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Encoding
public import Foundation
public import IdentifiedCollections
internal import MacOSSPI
internal import MemberwiseInit
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ManagedDisplayRecord: Hashable, Sendable {
    @CasePathable @dynamicMemberLookup public enum Activation: Hashable, Sendable {
        case current(SpaceRecord.ID)
        case transitioning
        case unavailable
    }

    public let displayUUID: UUID
    public let spaces: IdentifiedArrayOf<SpaceRecord>
    public let activation: Activation

    init(displayUUID: UUID, spaces: IdentifiedArrayOf<SpaceRecord>, currentSpaceID: SpaceRecord.ID? = nil) {
        self.init(displayUUID: displayUUID, spaces: spaces, activation: currentSpaceID.flatMap { id in spaces[id: id] }.map { space in .current(space.id) } ?? .unavailable)
    }

    fileprivate init(_ uuid: UUID, spaces: IdentifiedArrayOf<SpaceRecord>, identifier: String, on connection: Int32, current: SpaceRecord.ID? = nil) {
        let identity = identifier as CFString
        let native = SLSConnectionID(connection)
        let shown = SpaceRecord.identifier(native.managedDisplayGetCurrentSpace(identity)) ?? current
        self = native.managedDisplayIsAnimating(identity) ? Self(displayUUID: uuid, spaces: spaces, activation: .transitioning) : Self(displayUUID: uuid, spaces: spaces, currentSpaceID: shown)
    }

    public var showsFullScreenSpace: Bool { activation.current.flatMap { id in spaces[id: id] }?.isFullscreen == true }

    public func spaceIDs(matching kinds: Set<SpaceRecord.Kind> = [.desktop]) -> [SpaceRecord.ID] {
        spaces.compactMap { space in space.id != 0 && space.kind.map(kinds.contains) == true ? space.id : nil }
    }

    fileprivate var needsRecovery: Bool { spaces.isEmpty || activation == .unavailable || spaces.contains { $0.type == nil } }

    package func spaceID(for target: NativeSpaceTarget, from source: SpaceRecord.ID? = nil) -> SpaceRecord.ID? {
        switch target {
        case .space(let ordinal, let kinds): ordinal > 0 ? spaces.prefix { $0.id != 0 && $0.isManaged }.lazy.filter { $0.kind.map(kinds.contains) == true }.dropFirst(ordinal - 1).first?.id : nil
        case .spaceID(let id): id != 0 && spaces[id: id]?.isManaged == true ? id : nil
        case .previous: neighbor(of: source ?? activation.current, offsetBy: -1)
        case .next: neighbor(of: source ?? activation.current, offsetBy: 1)
        }
    }

    private func neighbor(of source: SpaceRecord.ID?, offsetBy offset: Int) -> SpaceRecord.ID? {
        let index = source.flatMap { id in spaceID(for: .spaceID(id)) }.flatMap { id in spaces.index(id: id) }.map { $0 + offset }
        return index.flatMap { index in spaces.indices.contains(index) ? spaceID(for: .spaceID(spaces[index].id)) : nil }
    }

    fileprivate func recovering(from description: Self?, read: (SpaceRecord.ID) -> SpaceRecord.TypeCode?) -> Self {
        let described = description?.spaces ?? []
        let rows = chain(described, spaces).uniqued(on: \.id).map { row in
            var space = spaces[id: row.id] ?? row
            space.type = space.type ?? row.type ?? read(row.id)
            return space
        }
        let current = activation == .unavailable ? description?.activation ?? activation : activation
        return Self(displayUUID: displayUUID, spaces: IdentifiedArray(uniqueElements: rows), activation: current)
    }
}

public enum SpaceLayout: Equatable, Sendable {
    case separate
    case shared(primary: UUID?)

    package func display(for target: NativeSpaceTarget? = nil, on displayUUID: UUID? = nil, in displays: [ManagedDisplayRecord]) throws(WindowServerError) -> ManagedDisplayRecord {
        let candidates: [ManagedDisplayRecord] =
            switch (self, displayUUID, target) {
            case (.shared(let primary), _, _): primary.flatMap { Dictionary(grouping: displays, by: \.displayUUID)[$0] } ?? displays
            case (.separate, let uuid?, _): displays.filter { $0.displayUUID == uuid }
            case (.separate, nil, .spaceID(let id)?): displays.filter { $0.spaces[id: id] != nil }
            case (.separate, nil, _): displays
            }
        let display = try WindowServerError.require(candidates.first, or: .absent)
        try WindowServerError.require(candidates.count == 1, .refused)
        return display
    }
}

public struct NativeSpaceSwitch: Codable, Equatable, Sendable {
    public let displayUUID: UUID
    public let fromSpaceID: SpaceRecord.ID
    public let spaceID: SpaceRecord.ID

    public var changed: Bool { fromSpaceID != spaceID }
}

public enum NativeSpaceTarget: Hashable, Sendable {
    case space(Int, matching: Set<SpaceRecord.Kind> = [.desktop])
    case previous
    case next
    case spaceID(SpaceRecord.ID)

    package var symbolicHotKeyID: UInt32? {
        let desktops = CGSSymbolicHotKey.firstDesktop.rawValue...CGSSymbolicHotKey.lastDesktop.rawValue
        return switch self {
        case .previous: CGSSymbolicHotKey.moveSpaceLeft.rawValue
        case .next: CGSSymbolicHotKey.moveSpaceRight.rawValue
        case .space(let index, let kinds) where kinds == [.desktop] && (1...desktops.count).contains(index): desktops.lowerBound + UInt32(index - 1)
        case .space, .spaceID: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    @MainActor public var spaceLayout: SpaceLayout { transport.spaceLayout() }

    public func managedDisplays() -> [ManagedDisplayRecord] { (try? withQueryConnection(transport.managedDisplays)) ?? [] }

    @discardableResult public func switchSpace(
        to target: NativeSpaceTarget, settlingWithin timeout: Duration, on displayUUID: UUID? = nil, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> NativeSpaceSwitch {
        try WindowServerError.checkCancellation()
        let layout = await spaceLayout
        let display = try layout.display(for: target, on: displayUUID, in: withQueryConnection(transport.managedDisplays))
        let current = try WindowServerError.require(display.activation.current, or: display.activation == .unavailable ? .unanswered : .refused)
        try WindowServerError.require(display.spaceID(for: .spaceID(current)) != nil, .refused)
        let destination = try WindowServerError.require(display.spaceID(for: target), or: .refused)
        let change = NativeSpaceSwitch(displayUUID: display.displayUUID, fromSpaceID: current, spaceID: destination)
        try requireOpen()
        let status: CGError = change.changed ? transport.setCurrentSpace(sharedConnectionID, layout == .separate ? change.displayUUID : nil, destination) : .success
        try WindowServerError.checkSubmission(status, awaitingObservation: true)
        try await clock.confirm(within: timeout) { [self] in
            let observed = try? SpaceLayout.separate.display(on: change.displayUUID, in: managedDisplays())
            return observed?.activation.current == destination && observed?.spaceID(for: .spaceID(destination)) != nil
        }
        return change
    }

    public func submitSpaceVisibility(_ visible: Bool, spaceIDs: [SpaceRecord.ID]) throws(WindowServerError) {
        try withQueryConnection { query throws(WindowServerError) in
            let ids = Array(spaceIDs.uniqued())
            try transport.spacesForChange(Set(ids), on: query)
            try transport.submitVisibility(visible, for: ids, on: sharedConnectionID)
        }
    }
}

extension ServerTransport {
    func submitVisibility(_ visible: Bool, for ids: [SpaceRecord.ID], on connection: Int32) throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        try WindowServerError.require(!ids.contains(0), .refused)
        try WindowServerError.checkSubmission(ids.isEmpty ? .success : setSpacesVisible(connection, ids, visible))
    }

    static func queryManagedDisplays(on connection: Int32) -> [ManagedDisplayRecord] {
        let listed = iteratedDisplays(on: connection)
        return listed.isEmpty || listed.contains(where: \.needsRecovery) ? recover(listed, on: connection) : listed
    }

    private static func recover(_ listed: [ManagedDisplayRecord], on connection: Int32) -> [ManagedDisplayRecord] {
        let described = describedDisplays(on: connection)
        let sources = Dictionary(grouping: listed, by: \.displayUUID).mapValues(\.count)
        let descriptions = Dictionary(grouping: described, by: \.displayUUID).compactMapValues { $0.count == 1 ? $0.first : nil }
        var types: [SpaceRecord.ID: SpaceRecord.TypeCode?] = [:]
        func directType(_ id: SpaceRecord.ID) -> SpaceRecord.TypeCode? {
            let type = types[id, default: SpaceRecord.directType(of: id, on: connection)]
            types.updateValue(type, forKey: id)
            return type
        }
        return chain(listed, described.lazy.filter { sources[$0.displayUUID] == nil }).map { record in
            let description = sources[record.displayUUID] == 1 ? descriptions[record.displayUUID] : nil
            return record.needsRecovery ? record.recovering(from: description, read: directType) : record
        }
    }

    private static func iteratedDisplays(on connection: Int32) -> [ManagedDisplayRecord] {
        let result = SLSConnectionID(connection).queryWindows([] as CFArray, options: [.spaces, .managedDisplays])
        defer { extendLifetime(result) }
        return result?.copyManagedDisplays().map { displays in
            sequence(state: displays) { $0.advance() ? $0 : nil }.map { display in
                let uuid = UUID(display.uuidBytes)
                let rows = display.copyManagedSpaces().map(spaceRecords) ?? []
                return ManagedDisplayRecord(uuid, spaces: IdentifiedArray(rows) { first, _ in first }, identifier: uuid.uuidString, on: connection)
            }
        } ?? []
    }

    private static func describedDisplays(on connection: Int32) -> [ManagedDisplayRecord] {
        let descriptions = SLSConnectionID(connection).copyManagedDisplaySpaces() as? [[String: Any]]
        return (descriptions ?? []).compactMap { description in
            (description[kCGSManagedDisplayIdentifierKey] as? String).flatMap { identifier in
                managedDisplayUUID(identifier).map { uuid in
                    let rows = (description[kCGSManagedDisplaySpacesKey] as? [[String: Any]] ?? []).compactMap { row in
                        spaceID(row).map { id in SpaceRecord(id: id, type: ServerTransport.integer(row[kCGSSpaceTypeKey]).map { SpaceRecord.TypeCode(source: .dictionary, code: $0) }) }
                    }
                    let current = (description[kCGSManagedDisplayCurrentSpaceKey] as? [String: Any]).flatMap(spaceID)
                    return ManagedDisplayRecord(uuid, spaces: IdentifiedArray(rows) { first, _ in first }, identifier: identifier, on: connection, current: current)
                }
            }
        }
    }

    private static func spaceID(_ row: [String: Any]) -> SpaceRecord.ID? {
        [row[kCGSSpaceManagedSpaceIDKey], row[kCGSSpaceID64Key]].firstNonNil { ServerTransport.integer($0).flatMap(SpaceRecord.identifier) }
    }
}
