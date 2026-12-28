internal import Algorithms
public import CasePaths
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
public import Foundation
public import IdentifiedCollections
internal import MacOSSPI
internal import MemberwiseInit
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum SpaceLayout: Equatable, Sendable {
    case separate
    case shared(primary: UUID?)
}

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

    public var showsFullScreenSpace: Bool { activation.current.flatMap { id in spaces[id: id] }?.isFullscreen == true }

    public var managedSpaceIDs: [SpaceRecord.ID] { Array(spaces.lazy.filter { $0.kind == .desktop && $0.id != 0 }.map(\.id)) }

    func spaceID(for target: NativeSpaceTarget) -> SpaceRecord.ID? {
        switch target {
        case .space(let ordinal) where ordinal > 0:
            spaces.prefix { $0.id != 0 && $0.isManaged }.lazy.filter { $0.kind == .desktop }.dropFirst(ordinal - 1).first?.id
        case .spaceID(let id) where id != 0 && spaces[id: id]?.isManaged == true: id
        case .previous: adjacentSpace(offsetBy: -1)
        case .next: adjacentSpace(offsetBy: 1)
        case .space, .spaceID: nil
        }
    }

    private func adjacentSpace(offsetBy offset: Int) -> SpaceRecord.ID? {
        activation.current.flatMap { spaces.index(id: $0) }.map { $0 + offset }.flatMap { index in
            switch index {
            case _ where spaces.indices.contains(index): spaceID(for: .spaceID(spaces[index].id))
            default: nil
            }
        }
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

// --- [SPACE_ACTIVATION]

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
        try WindowServerError.checkCancellation()
        switch resolved.spaceID {
        case resolved.fromSpaceID: return resolved
        default:
            try withQueryConnection { _ throws(WindowServerError) in
                try WindowServerError.checkCancellation()
                let status: CGError =
                    switch (layout, transport.setMainSpace) {
                    case (.shared, let submit?): submit(sharedConnectionID, resolved.spaceID)
                    default: transport.setCurrentSpace(sharedConnectionID, resolved.displayUUID, resolved.spaceID)
                    }
                try SpaceChange.checkSubmission(status, awaitingObservation: true)
            }
            return try await SpaceChange.settled(within: timeout, clock: clock) { [self] in
                let matches = managedDisplays().filter { $0.displayUUID == resolved.displayUUID }
                return switch (matches.count, matches.first) {
                case (1, let display?) where display.activation.current == resolved.spaceID && display.spaceID(for: .spaceID(resolved.spaceID)) != nil: resolved
                default: nil
                }
            }
        }
    }

    private func destination(of target: NativeSpaceTarget, on displayUUID: UUID?, layout: SpaceLayout) throws(WindowServerError) -> NativeSpaceSwitch {
        let displays = try withQueryConnection(transport.managedDisplays)
        func unique(_ candidates: [ManagedDisplayRecord]) throws(WindowServerError) -> ManagedDisplayRecord {
            switch (candidates.count, candidates.first) {
            case (1, let display?): display
            case (0, _): throw .absent
            default: throw .refused
            }
        }
        let display: ManagedDisplayRecord =
            switch (layout, displayUUID, target) {
            case (.shared(let primary), _, _):
                switch primary.map({ uuid in displays.filter { $0.displayUUID == uuid } }) {
                case let matches? where !matches.isEmpty: try unique(matches)
                default: try unique(displays)
                }
            case (.separate, let uuid?, _): try unique(displays.filter { $0.displayUUID == uuid })
            case (.separate, nil, .spaceID(let id)): try unique(displays.filter { $0.spaces[id: id] != nil })
            case (.separate, nil, .space), (.separate, nil, .previous), (.separate, nil, .next): try unique(displays)
            }
        return switch (display.activation, display.spaceID(for: target)) {
        case (.current(let current), let spaceID?) where display.spaceID(for: .spaceID(current)) != nil:
            NativeSpaceSwitch(displayUUID: display.displayUUID, fromSpaceID: current, spaceID: spaceID)
        case (.current, _), (.transitioning, _): throw .refused
        case (.unavailable, _): throw .unanswered
        }
    }

    public func submitSpaceVisibility(_ visible: Bool, spaceIDs: [SpaceRecord.ID]) throws(WindowServerError) {
        try withQueryConnection { query throws(WindowServerError) in
            let ids = Array(spaceIDs.uniqued())
            _ = try transport.spacesForChange(Set(ids), on: query)
            try transport.submitVisibility(visible, for: ids, on: sharedConnectionID)
        }
    }
}

extension ServerTransport {
    func submitVisibility(_ visible: Bool, for ids: [SpaceRecord.ID], on connection: Int32) throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        switch ids {
        case []: ()
        case _ where ids.contains(0): throw .refused
        default: try SpaceChange.checkSubmission(setSpacesVisible(connection, ids, visible))
        }
    }

    // --- [DISPLAY_ENUMERATION]

    static func queryManagedDisplays(on connectionID: Int32) -> [ManagedDisplayRecord] {
        let displays: SLSManagedDisplayIterator? = unsafe (SLSWindowQueryWindows?(connectionID, [] as CFArray, (1 << 2) | (1 << 3))?.takeRetainedValue()).flatMap { result in
            unsafe SLSWindowQueryResultCopyManagedDisplays?(result)?.takeRetainedValue()
        }
        let records: [ManagedDisplayRecord] =
            switch (displays, SLSManagedDisplayIteratorAdvance) {
            case (let displays?, let advance?):
                sequence(state: displays) { iterator in
                    switch advance(iterator) {
                    case true: iterator
                    case false: nil
                    }
                }.compactMap { display in
                    (SLSManagedDisplayIteratorGetUUIDBytes?(display)).map { bytes in
                        let uuid = withUnsafeBytes(of: bytes) { raw in unsafe UUID(uuid: raw.loadUnaligned(as: uuid_t.self)) }
                        let rows = IdentifiedArray(spaceRecords(unsafe SLSManagedDisplayIteratorCopyManagedSpaces?(display)?.takeRetainedValue()) ?? []) { first, _ in first }
                        return managedDisplay(uuid, spaces: rows, identifier: uuid.uuidString, on: connectionID)
                    }
                }
            default: []
            }
        switch records {
        case _ where records.isEmpty || records.contains(where: { $0.spaces.isEmpty || $0.activation == .unavailable }):
            let descriptions = unsafe SLSCopyManagedDisplaySpaces?(connectionID)?.takeRetainedValue() as? [[String: Any]]
            let recovered = (descriptions ?? []).compactMap { description -> ManagedDisplayRecord? in
                (description["Display Identifier"] as? String).flatMap { identifier in
                    managedDisplayUUID(identifier).map { uuid in
                        let prior = records.first { $0.displayUUID == uuid }
                        let rows = (description["Spaces"] as? [[String: Any]] ?? []).compactMap { row in
                            spaceID(row).map { id in
                                prior?.spaces[id: id] ?? (row["type"] as? UInt32).map { SpaceRecord(id: id, rawType: $0) } ?? SpaceRecord(confirmed: id, on: connectionID, reading: [])
                            }
                        }
                        let spaces = IdentifiedArray(rows + (prior?.spaces.elements ?? [])) { first, _ in first }
                        let current = (description["Current Space"] as? [String: Any]).flatMap(spaceID)
                        return managedDisplay(uuid, spaces: spaces, identifier: identifier, on: connectionID, current: current)
                    }
                }
            }
            let fallback = recovered.keyed(by: \.displayUUID) { _, first, _ in first }
            let merged = records.map { record in
                switch fallback[record.displayUUID] {
                case let recovered? where record.spaces.isEmpty || record.activation == .unavailable: recovered
                default: record
                }
            }
            return Array((merged + recovered).uniqued(on: \.displayUUID))
        default: return records
        }
    }

    private static func spaceID(_ row: [String: Any]) -> SpaceRecord.ID? { [row["ManagedSpaceID"], row["id64"]].firstNonNil { ($0 as? UInt64).flatMap(SpaceRecord.identifier) } }

    private static func managedDisplay(_ uuid: UUID, spaces: IdentifiedArrayOf<SpaceRecord>, identifier: String, on connection: Int32, current: SpaceRecord.ID? = nil) -> ManagedDisplayRecord {
        let identity = identifier as CFString
        let activation: ManagedDisplayRecord.Activation =
            switch SLSManagedDisplayIsAnimating?(connection, identity) {
            case true?: .transitioning
            case false?, nil:
                ((SLSManagedDisplayGetCurrentSpace?(connection, identity)).flatMap(SpaceRecord.identifier) ?? current).flatMap { spaces[id: $0] }.map { .current($0.id) } ?? .unavailable
            }
        return ManagedDisplayRecord(displayUUID: uuid, spaces: spaces, activation: activation)
    }
}
