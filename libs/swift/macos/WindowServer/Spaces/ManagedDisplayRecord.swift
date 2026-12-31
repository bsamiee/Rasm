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
        let shown = (SLSManagedDisplayGetCurrentSpace?(connection, identity)).flatMap(SpaceRecord.identifier) ?? current
        self =
            SLSManagedDisplayIsAnimating?(connection, identity) == true
            ? Self(displayUUID: uuid, spaces: spaces, activation: .transitioning) : Self(displayUUID: uuid, spaces: spaces, currentSpaceID: shown)
    }

    public var showsFullScreenSpace: Bool { activation.current.flatMap { id in spaces[id: id] }?.isFullscreen == true }
    public var managedSpaceIDs: [SpaceRecord.ID] { Array(spaces.lazy.filter { $0.kind == .desktop && $0.id != 0 }.map(\.id)) }
    fileprivate var needsRecovery: Bool { spaces.isEmpty || activation == .unavailable || spaces.contains { $0.type == nil } }

    package func spaceID(for target: NativeSpaceTarget, from source: SpaceRecord.ID? = nil) -> SpaceRecord.ID? {
        switch target {
        case .space(let ordinal): ordinal > 0 ? spaces.prefix { $0.id != 0 && $0.isManaged }.lazy.filter { $0.kind == .desktop }.dropFirst(ordinal - 1).first?.id : nil
        case .spaceID(let id): id != 0 && spaces[id: id]?.isManaged == true ? id : nil
        case .previous: neighbor(of: source ?? activation.current, offsetBy: -1)
        case .next: neighbor(of: source ?? activation.current, offsetBy: 1)
        }
    }

    private func neighbor(of source: SpaceRecord.ID?, offsetBy offset: Int) -> SpaceRecord.ID? {
        let index = source.flatMap { id in spaceID(for: .spaceID(id)) }.flatMap { id in spaces.index(id: id) }.map { $0 + offset }
        return index.flatMap { index in spaces.indices.contains(index) ? spaceID(for: .spaceID(spaces[index].id)) : nil }
    }

    fileprivate func recovering(from description: Self) -> Self {
        let rows = description.spaces.map { row in spaces[id: row.id] ?? row }
        return Self(displayUUID: displayUUID, spaces: IdentifiedArray(rows + spaces.elements) { first, _ in first }, activation: activation == .unavailable ? description.activation : activation).typed
        { id in description.spaces[id: id]?.type }
    }

    fileprivate func typed(by read: (SpaceRecord.ID) -> SpaceRecord.TypeCode?) -> Self {
        let rows = spaces.map { row in
            var space = row
            space.type = space.type ?? read(space.id)
            return space
        }
        return Self(displayUUID: displayUUID, spaces: IdentifiedArray(uniqueElements: rows), activation: activation)
    }
}

public enum SpaceLayout: Equatable, Sendable {
    case separate
    case shared(primary: UUID?)

    package func display(for target: NativeSpaceTarget, on displayUUID: UUID?, in displays: [ManagedDisplayRecord]) throws(WindowServerError) -> ManagedDisplayRecord {
        let candidates: [ManagedDisplayRecord] =
            switch (self, displayUUID, target) {
            case (.shared(let primary?), _, _) where displays.contains(where: { $0.displayUUID == primary }): displays.filter { $0.displayUUID == primary }
            case (.separate, let uuid?, _): displays.filter { $0.displayUUID == uuid }
            case (.separate, nil, .spaceID(let id)): displays.filter { $0.spaces[id: id] != nil }
            case (.shared, _, _), (.separate, nil, _): displays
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
    case space(Int)
    case previous
    case next
    case spaceID(SpaceRecord.ID)

    package var symbolicHotKeyID: UInt32? {
        switch self {
        case .previous: 79
        case .next: 81
        case .space(let index) where (1...16).contains(index): UInt32(117 + index)
        case .space, .spaceID: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ServerConnection {
    @MainActor public var spaceLayout: SpaceLayout { transport.spaceLayout() }

    public func managedDisplays() -> [ManagedDisplayRecord] { (try? withQueryConnection(transport.managedDisplays)) ?? [] }

    public func currentSpacesByDisplay() -> [UUID: SpaceRecord.ID] {
        Dictionary(managedDisplays().compactMap { display in display.activation.current.map { spaceID in (display.displayUUID, spaceID) } }) { first, _ in first }
    }

    @discardableResult public func switchSpace(
        to target: NativeSpaceTarget, settlingWithin timeout: Duration, on displayUUID: UUID? = nil, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(WindowServerError) -> NativeSpaceSwitch {
        try WindowServerError.checkCancellation()
        let layout = await spaceLayout
        let resolved = try destination(of: target, on: displayUUID, layout: layout)
        return try await resolved.changed ? perform(resolved, in: layout, settlingWithin: timeout, clock: clock) : resolved
    }

    public func submitSpaceVisibility(_ visible: Bool, spaceIDs: [SpaceRecord.ID]) throws(WindowServerError) {
        try withQueryConnection { query throws(WindowServerError) in
            let ids = Array(spaceIDs.uniqued())
            try transport.spacesForChange(Set(ids), on: query)
            try transport.submitVisibility(visible, for: ids, on: sharedConnectionID)
        }
    }

    private func perform(_ change: NativeSpaceSwitch, in layout: SpaceLayout, settlingWithin timeout: Duration, clock: some Clock<Duration>) async throws(WindowServerError) -> NativeSpaceSwitch {
        try requireOpen()
        let display = layout == .separate ? change.displayUUID : nil
        try WindowServerError.checkSubmission(transport.setCurrentSpace(sharedConnectionID, display, change.spaceID), awaitingObservation: true)
        return try await clock.settled(within: timeout) { [self] () throws(WindowServerError) -> NativeSpaceSwitch? in
            let matches = managedDisplays().filter { $0.displayUUID == change.displayUUID }
            return matches.count == 1 && matches[0].activation.current == change.spaceID && matches[0].spaceID(for: .spaceID(change.spaceID)) != nil ? change : nil
        }
    }

    private func destination(of target: NativeSpaceTarget, on displayUUID: UUID?, layout: SpaceLayout) throws(WindowServerError) -> NativeSpaceSwitch {
        let display = try layout.display(for: target, on: displayUUID, in: withQueryConnection(transport.managedDisplays))
        switch (display.activation, display.spaceID(for: target)) {
        case (.current(let current), let spaceID?) where display.spaceID(for: .spaceID(current)) != nil:
            return NativeSpaceSwitch(displayUUID: display.displayUUID, fromSpaceID: current, spaceID: spaceID)
        case (.current, _), (.transitioning, _): throw .refused
        case (.unavailable, _): throw .unanswered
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
        let described = listed.isEmpty || listed.contains(where: \.needsRecovery) ? describedDisplays(on: connection) : []
        let (sources, descriptions) = (Dictionary(grouping: listed, by: \.displayUUID), Dictionary(grouping: described, by: \.displayUUID))
        let recovered = listed.map { record in
            let matches = sources[record.displayUUID]?.count == 1 && record.needsRecovery ? descriptions[record.displayUUID] ?? [] : []
            return matches.count == 1 ? record.recovering(from: matches[0]) : record
        }
        let displays = recovered + described.filter { sources[$0.displayUUID] == nil }
        let missing = Set(displays.flatMap { $0.spaces.compactMap { $0.type == nil ? $0.id : nil } })
        let types = Dictionary(uniqueKeysWithValues: missing.compactMap { id in SpaceRecord.directType(of: id, on: connection).map { (id, $0) } })
        return displays.map { display in display.typed { types[$0] } }
    }

    private static func iteratedDisplays(on connection: Int32) -> [ManagedDisplayRecord] {
        let displays: SLSManagedDisplayIterator? = unsafe (SLSWindowQueryWindows?(connection, [] as CFArray, (1 << 2) | (1 << 3))?.takeRetainedValue()).flatMap { result in
            unsafe SLSWindowQueryResultCopyManagedDisplays?(result)?.takeRetainedValue()
        }
        return switch (displays, SLSManagedDisplayIteratorAdvance) {
        case (let displays?, let advance?):
            sequence(state: displays) { advance($0) ? $0 : nil }.compactMap { display in
                (SLSManagedDisplayIteratorGetUUIDBytes?(display)).map { bytes in
                    let uuid = withUnsafeBytes(of: bytes) { raw in unsafe UUID(uuid: raw.loadUnaligned(as: uuid_t.self)) }
                    let rows = spaceRecords(unsafe SLSManagedDisplayIteratorCopyManagedSpaces?(display)?.takeRetainedValue()) ?? []
                    return ManagedDisplayRecord(uuid, spaces: IdentifiedArray(rows) { first, _ in first }, identifier: uuid.uuidString, on: connection)
                }
            }
        default: []
        }
    }

    private static func describedDisplays(on connection: Int32) -> [ManagedDisplayRecord] {
        let descriptions = unsafe SLSCopyManagedDisplaySpaces?(connection)?.takeRetainedValue() as? [[String: Any]]
        return (descriptions ?? []).compactMap { description in
            (description["Display Identifier"] as? String).flatMap { identifier in
                managedDisplayUUID(identifier).map { uuid in
                    let rows = (description["Spaces"] as? [[String: Any]] ?? []).compactMap { row in
                        spaceID(row).map { id in SpaceRecord(id: id, type: ServerTransport.integer(row["type"]).map { SpaceRecord.TypeCode(source: .dictionary, code: $0) }) }
                    }
                    let current = (description["Current Space"] as? [String: Any]).flatMap(spaceID)
                    return ManagedDisplayRecord(uuid, spaces: IdentifiedArray(rows) { first, _ in first }, identifier: identifier, on: connection, current: current)
                }
            }
        }
    }

    private static func spaceID(_ row: [String: Any]) -> SpaceRecord.ID? { [row["ManagedSpaceID"], row["id64"]].firstNonNil { ServerTransport.integer($0).flatMap(SpaceRecord.identifier) } }
}
