public import AppKit
internal import CasePathsCore
public import CoreGraphics
internal import Darwin
internal import Desktop
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
public import IdentifiedCollections
internal import MacOSSPI
public import Processes
public import System
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum ParkPolicy: Equatable, Sendable {
    case automatic(level: Int32 = 400, peek: Double = 1)
    case unmanagedSpace(level: Int32 = 400)
    case offscreenCorner(peek: Double = 1)
}

public struct ParkedWindowEntry: Codable, Hashable, Identifiable, Sendable {
    public struct ParkingSpace: Codable, Hashable, Sendable {
        public let id: SpaceRecord.ID
        let token: UUID
        let bridged: Bool

        var backend: skylight_space_backend { bridged ? .fallback : .native }
    }

    public enum Placement: Codable, Hashable, Sendable {
        case space(ParkingSpace, restore: SpaceRecord.ID?)
        case offscreen(frame: CGRect)
        case displaced(frame: CGRect)

        fileprivate var space: ParkingSpace? {
            switch self {
            case .space(let space, _): space
            case .offscreen, .displaced: nil
            }
        }
    }

    struct Identity: Codable, Hashable, Sendable {
        let session: Int32
        let pid: pid_t
        let processStart: UInt64
        let connection: Int32
    }

    fileprivate enum Phase: Codable, Hashable, Sendable {
        case prepared
        case parked
        case restoring(space: SpaceRecord.ID?)
        case cleanupPending
    }

    public let id: CGWindowID
    public fileprivate(set) var placement: Placement
    public let originalFrame: CGRect
    public let parkedAt: Date
    fileprivate let identity: Identity
    fileprivate var phase: Phase

    fileprivate init(id: CGWindowID, placement: Placement, originalFrame: CGRect, parkedAt: Date, identity: Identity, phase: Phase = .prepared) {
        (self.id, self.placement, self.originalFrame, self.parkedAt, self.identity, self.phase) = (id, placement, originalFrame, parkedAt, identity, phase)
    }
}

package struct UnmanagedSpaceClient: Sendable {
    struct Window: Sendable {
        let identity: ParkedWindowEntry.Identity
        let frame: CGRect
    }

    var session: @Sendable () throws(WindowServerError) -> Int32
    var hasExited: @Sendable (ParkedWindowEntry.Identity) -> Bool
    var window: @Sendable (CGWindowID) throws(WindowServerError) -> Window?
    var membership: @Sendable (CGWindowID, skylight_space_backend) -> [SpaceRecord.ID]?
    var spaceExists: @Sendable (SpaceRecord.ID, skylight_space_backend) -> Bool?
    var owns: @Sendable (ParkedWindowEntry.ParkingSpace) -> Bool
    var create: @Sendable (Int32) throws(WindowServerError) -> ParkedWindowEntry.ParkingSpace
    var destroy: @Sendable (ParkedWindowEntry.ParkingSpace) throws(WindowServerError) -> Void
    var move: @Sendable (CGWindowID, SpaceRecord.ID, skylight_space_backend) throws(WindowServerError) -> Void
    var remove: @Sendable (CGWindowID, SpaceRecord.ID, skylight_space_backend) throws(WindowServerError) -> Void
    var frame: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> CGRect?
    var write: @Sendable (CGWindowID, pid_t, CGRect) throws(WindowServerError) -> CGRect
    var displays: @Sendable () throws(WindowServerError) -> [CGRect] = { [] }
    var now: @Sendable () -> Date = Date.init

    package static func live(_ connection: ServerConnection) -> Self {
        let session = Result { () throws(WindowServerError) -> Int32 in try WindowServerError.catching { try audit_token_to_asid(ProcessInstance.current().auditToken()) } }
        return Self(
            session: { () throws(WindowServerError) in try session.get() }, hasExited: { identity in ProcessInstance(pid: identity.pid, started: identity.processStart).hasExited },
            window: { windowID throws(WindowServerError) in
                let record = try connection.window(id: windowID, reading: [])
                return switch (record, record?.ownerConnection) {
                case (let record?, let owner?) where owner > 0 && record.ownerPID > 0:
                    try WindowServerError.catching {
                        let process = try ProcessInstance(of: record.ownerPID)
                        return Window(identity: .init(session: try session.get(), pid: process.pid, processStart: process.started, connection: owner), frame: record.bounds)
                    }
                case (nil, _) where SkyLightRegistry.publicWindows([windowID])?.isEmpty == true: nil
                default: throw WindowServerError.unanswered
                }
            },
            membership: { windowID, backend in
                (copySkyLightWindowSpaces(connection: connection.sharedConnectionID, windows: [windowID].span, options: 0x7, backend: backend) as? [NSNumber])?.map { space in
                    SpaceRecord.ID(rawValue: space.uint64Value)
                }
            },
            spaceExists: { spaceID, backend in
                var exists = false
                return unsafe skyLightSpaceExists(on: connection.sharedConnectionID, space: spaceID.rawValue, backend: backend, exists: &exists) == .success ? exists : nil
            }, owns: { space in copySkyLightSpaceName(connection: connection.sharedConnectionID, space: space.id.rawValue, backend: space.backend) as String? == space.token.uuidString },
            create: { level throws(WindowServerError) in
                let token = UUID()
                var created = try skylight_unmanaged_space.acquire(on: connection.sharedConnectionID, level: level, recoveryName: token.uuidString as CFString)
                let space = ParkedWindowEntry.ParkingSpace(id: .init(rawValue: created.space_id), token: token, bridged: created.bridged)
                created.space_id = 0
                return space
            },
            destroy: { space throws(WindowServerError) in
                try WindowServerError.check(
                    destroySkyLightParkingSpace(connection: connection.sharedConnectionID, space: space.id.rawValue, backend: space.backend, recoveryName: space.token.uuidString as CFString))
            },
            move: { windowID, spaceID, backend throws(WindowServerError) in
                try WindowServerError.check(
                    moveSkyLightWindows(connection: connection.sharedConnectionID, to: spaceID.rawValue, windows: [windowID].span, options: 0x7, backend: backend) ? .success : .cannotComplete)
            },
            remove: { windowID, spaceID, backend throws(WindowServerError) in
                try WindowServerError.check(
                    removeSkyLightWindows(connection: connection.sharedConnectionID, windows: [windowID].span, from: [spaceID.rawValue].span, backend: backend) ? .success : .cannotComplete)
            }, frame: connection.windowAccess.frame, write: { windowID, pid, frame throws(WindowServerError) in try connection.frameWriter.write(frame, to: windowID, pid: pid) },
            displays: { () throws(WindowServerError) in try WindowServerError.catching { try Display.ids().map(\.bounds) } })
    }
}

public actor UnmanagedSpaceRegistry {
    private enum SpaceLease {
        case owned(ParkedWindowEntry.ParkingSpace)
        case retiring(ParkedWindowEntry.ParkingSpace)
    }

    private let client: UnmanagedSpaceClient
    private let policy: ParkPolicy
    private let journal: JSONFile<[ParkedWindowEntry]>?
    private let queue = DispatchSerialQueue(label: String(reflecting: UnmanagedSpaceRegistry.self))
    private var space: SpaceLease?
    private var entries: IdentifiedArrayOf<ParkedWindowEntry> = []
    private var journalLoaded = false

    package init(client: UnmanagedSpaceClient, policy: ParkPolicy = .automatic(), stateDirectory: FilePath? = nil) {
        self.client = client
        self.policy = policy
        journal = stateDirectory.map { directory in
            JSONFile(
                directory.appending("spaces-journal.json").url, encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes], dateEncodingStrategy: .iso8601),
                decoder: JSONDecoder(dateDecodingStrategy: .iso8601))
        }
    }

    public init(connection: ServerConnection, policy: ParkPolicy = .automatic(), stateDirectory: FilePath? = nil) {
        self.init(client: .live(connection), policy: policy, stateDirectory: stateDirectory)
    }

    isolated deinit { _ = Result { () throws(WindowServerError) in try shutdown() } }

    public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    public var parked: IdentifiedArrayOf<ParkedWindowEntry> { entries.filter { entry in entry.phase == .parked } }

    // --- [PARKING]

    public func park(windowID: CGWindowID, displayBounds: CGRect, requiringSpace: Bool = false) throws(WindowServerError) -> ParkedWindowEntry {
        try loadPendingJournal()
        switch space {
        case .retiring?: try release(affected: [])
        case .owned?, nil: ()
        }
        let window = try client.window(windowID)
        switch (window, entries[id: windowID]) {
        case (nil, _): throw WindowServerError.absent
        case (let window?, let prior?) where window.identity == prior.identity && prior.phase == .parked:
            switch prior.placement {
            case .offscreen where requiringSpace: throw .refused
            default: try confirmParking(prior, pid: window.identity.pid)
            }
            return prior
        case (let window?, let prior?) where client.hasExited(prior.identity):
            _ = try settle([prior], to: nil, includingOrphans: false)
            return try park(windowID, window: window, display: displayBounds, requiringSpace: requiringSpace)
        case (.some, .some): throw WindowServerError.refused
        case (let window?, nil): return try park(windowID, window: window, display: displayBounds, requiringSpace: requiringSpace)
        }
    }

    private func confirmParking(_ entry: ParkedWindowEntry, pid: pid_t) throws(WindowServerError) {
        switch entry.placement {
        case .space(let space, let restore): try requireMembership(of: entry.id, to: space.id, excluding: restore, backend: space.backend)
        case .offscreen(let hidden), .displaced(let hidden):
            switch try client.frame(entry.id, pid) {
            case hidden: ()
            case let observed: throw .readBack(observed.map(AttributeScalar.rect))
            }
        }
    }

    private func park(_ id: CGWindowID, window: UnmanagedSpaceClient.Window, display: CGRect, requiringSpace: Bool) throws(WindowServerError) -> ParkedWindowEntry {
        func offscreenPlan(_ peek: Double) throws(WindowServerError) -> (ParkedWindowEntry.Placement, CGRect) {
            let frame =
                switch try client.frame(id, window.identity.pid) {
                case let observed? where observed.isFiniteNonEmpty: observed
                default: throw .unanswered
                }
            return (try offscreen(frame, display: display, peek: peek), frame)
        }
        let plan: (placement: ParkedWindowEntry.Placement, original: CGRect) =
            switch policy {
            case .offscreenCorner where requiringSpace: throw .refused
            case .offscreenCorner(let peek): try offscreenPlan(peek)
            case .unmanagedSpace(let level): (try nativePlacement(of: id, level: level), window.frame)
            case .automatic(let level, let peek):
                switch Result(catching: { () throws(WindowServerError) in try nativePlacement(of: id, level: level) }) {
                case .success(let native): (native, window.frame)
                case .failure(let error) where !requiringSpace && error.is(\.windowServer): try offscreenPlan(peek)
                case .failure(let error): throw error
                }
            }
        var entry = ParkedWindowEntry(id: id, placement: plan.placement, originalFrame: plan.original, parkedAt: client.now(), identity: window.identity)
        try store(entry)
        try requireIdentity(of: entry)
        switch plan.placement {
        case .space(let space, let restore) where client.owns(space):
            try client.move(id, space.id, space.backend)
            try requireMembership(of: id, to: space.id, excluding: restore, backend: space.backend)
        case .space: throw .unanswered
        case .offscreen(let hidden), .displaced(let hidden): entry.placement = try .offscreen(frame: client.write(id, window.identity.pid, hidden))
        }
        try requireIdentity(of: entry)
        entry.phase = .parked
        try store(entry)
        return entry
    }

    private func nativePlacement(of id: CGWindowID, level: Int32) throws(WindowServerError) -> ParkedWindowEntry.Placement {
        let owner =
            switch space {
            case .owned(let owned)?: owned
            case .retiring?: throw WindowServerError.refused
            case nil: try client.create(level)
            }
        space = .owned(owner)
        return switch client.membership(id, owner.backend) {
        case let spaces? where spaces.count == 1 && spaces[0] != 0 && spaces[0] != owner.id && client.owns(owner): .space(owner, restore: spaces[0])
        default: throw .init(CGError.notImplemented)
        }
    }

    private func offscreen(_ frame: CGRect, display: CGRect, peek: Double) throws(WindowServerError) -> ParkedWindowEntry.Placement {
        let inset = try (frame.isFiniteNonEmpty && display.isFiniteNonEmpty && peek.isFinite ? .success(max(0, peek)) : Result<Double, WindowServerError>.failure(.invalidValue(.rect(frame)))).get()
        let others = try client.displays().filter { bounds in bounds != display }
        let corner = CGRect(origin: CGPoint(x: display.maxX - inset, y: display.maxY - inset), size: frame.size)
        let centered = CGRect(origin: CGPoint(x: display.midX - frame.width / 2, y: display.midY - frame.height / 2), size: frame.size)
        let hidden = others.contains { $0.intersects(corner) } ? centered.parked(beyond: .right, of: display, peek: inset, avoiding: others) : corner
        return switch others.first(where: { $0.intersection(hidden).isFiniteNonEmpty }) {
        case .some: throw .refused
        case nil: .offscreen(frame: hidden)
        }
    }

    // --- [RECOVERY]

    public func retainRestoration(windowID: CGWindowID, process: ProcessInstance, originalFrame: CGRect, expectedFrame: CGRect) throws(WindowServerError) {
        switch originalFrame.isFiniteNonEmpty {
        case false: throw .invalidValue(.rect(originalFrame))
        case true: ()
        }
        let session = try client.session()
        let window: UnmanagedSpaceClient.Window
        switch try client.window(windowID) {
        case nil: return
        case let live? where live.identity.session == session && live.identity.pid == process.pid && live.identity.processStart == process.started && live.identity.connection > 0: window = live
        case .some: throw .refused
        }
        let identity = window.identity
        try loadPendingJournal()
        let prior = entries[id: windowID]
        switch (prior, prior?.placement) {
        case (let prior?, .displaced?) where prior.identity == identity && prior.originalFrame == originalFrame: return
        case (.some, _): throw .refused
        case (nil, _) where Self.matchesFrame(window.frame, originalFrame): return
        case (nil, _) where Self.matchesFrame(window.frame, expectedFrame):
            try store(.init(id: windowID, placement: .displaced(frame: window.frame), originalFrame: originalFrame, parkedAt: client.now(), identity: identity))
        case (nil, _) where !window.frame.isFiniteNonEmpty: throw .unanswered
        case (nil, _): throw .readBack(.rect(window.frame))
        }
    }

    public func unpark(windowID: CGWindowID, targetSpaceID: SpaceRecord.ID? = nil) throws(WindowServerError) -> ParkedWindowEntry? {
        try settle(entries[id: windowID].map { [$0] } ?? [], to: targetSpaceID, includingOrphans: false).first
    }

    public func recoverPendingJournal() throws(WindowServerError) -> [ParkedWindowEntry] {
        try loadPendingJournal(reloading: true)
        return try settle(entries.elements, to: nil)
    }

    public func shutdown() throws(WindowServerError) { _ = try settle(entries.elements, to: nil) }

    private func settle(_ pending: [ParkedWindowEntry], to destination: SpaceRecord.ID?, includingOrphans: Bool = true) throws(WindowServerError) -> [ParkedWindowEntry] {
        let session = try (pending.isEmpty ? nil : client.session())
        let results = pending.map { entry in
            Result { () throws(WindowServerError) -> ParkedWindowEntry? in
                switch entry.phase {
                case _ where isForeign(entry, to: session): throw .refused
                case _ where entry.identity.session != session && entry.placement.space.map(client.owns) != true:
                    try update { entries in entries[id: entry.id] = nil }
                    return nil
                case .cleanupPending: return nil
                case .prepared, .parked, .restoring:
                    let restored = try restore(entry, to: destination)
                    var cleanup: ParkedWindowEntry? = entry
                    cleanup?.phase = .cleanupPending
                    let isLast = entry.placement.space.map { space in
                        !entries.contains { other in other.id != entry.id && other.identity.session == session && other.placement.space == space && other.phase != .cleanupPending }
                    }
                    let remainder = isLast == true ? cleanup : nil
                    try update { entries in entries[id: entry.id] = remainder }
                    return restored ? entry : nil
                }
            }
        }
        let affected = includingOrphans ? nil : Set(pending.compactMap(\.placement.space))
        let cleanup = Result { () throws(WindowServerError) -> ParkedWindowEntry? in
            try release(affected: affected)
            return nil
        }
        let failures = (results + [cleanup]).flatMap { outcome in outcome[case: \.failure]?.errors ?? [] }
        return switch failures {
        case []: results.compactMap { $0[case: \.success].flatMap(\.self) }
        default: throw .recoveryPending(failures)
        }
    }

    private func restore(_ entry: ParkedWindowEntry, to destination: SpaceRecord.ID?) throws(WindowServerError) -> Bool {
        let identity = entry.identity
        let window: UnmanagedSpaceClient.Window
        switch try client.window(entry.id) {
        case let live? where live.identity == identity: window = live
        default: return false
        }
        var restoring = entry
        switch entry.placement {
        case .displaced(let source):
            let observed = try window.frame == source ? client.write(entry.id, identity.pid, entry.originalFrame) : window.frame
            switch observed {
            case let frame where Self.matchesFrame(frame, entry.originalFrame): ()
            case let displaced where displaced.isFiniteNonEmpty: throw .readBack(.rect(displaced))
            default: throw .unanswered
            }
        case .space(let space, let original):
            let target =
                switch entry.phase {
                case .restoring(let requested): requested
                case .prepared, .parked, .cleanupPending: destination ?? original
                }
            switch (target, client.membership(entry.id, space.backend)) {
            case (space.id, _): throw .refused
            case (_, nil): throw .unanswered
            case (_, let membership?) where membership.contains(space.id):
                switch target {
                case _ where !client.owns(space): throw .refused
                case let id? where client.spaceExists(id, space.backend) == true: ()
                case nil where membership.contains(where: { $0 != space.id && $0 != 0 }): ()
                default: throw .unanswered
                }
                restoring.phase = .restoring(space: target)
                try store(restoring)
                try requireIdentity(of: entry)
                switch target {
                case let target?: try client.move(entry.id, target, space.backend)
                case nil: try client.remove(entry.id, space.id, space.backend)
                }
                try requireMembership(of: entry.id, to: target, excluding: space.id, backend: space.backend)
            case (_, let membership?) where target.map({ Set(membership) == [$0] }) ?? membership.contains(where: { $0 != 0 }): ()
            default: throw .unansweredMayHaveRun
            }
        case .offscreen(let hidden):
            switch try client.frame(entry.id, identity.pid) {
            case hidden:
                restoring.phase = .restoring(space: nil)
                try store(restoring)
                try requireIdentity(of: entry)
                _ = try client.write(entry.id, identity.pid, entry.originalFrame)
            case entry.originalFrame where entry.phase != .prepared: ()
            default: throw .unansweredMayHaveRun
            }
        }
        try requireIdentity(of: entry)
        return true
    }

    private static func matchesFrame(_ observed: CGRect, _ expected: CGRect) -> Bool {
        let tolerance = FrameWritePolicy().readBackTolerance
        return observed.isFiniteNonEmpty && expected.isFiniteNonEmpty && abs(observed.minX - expected.minX) <= tolerance && abs(observed.minY - expected.minY) <= tolerance
            && abs(observed.width - expected.width) <= tolerance && abs(observed.height - expected.height) <= tolerance
    }

    private func release(affected: Set<ParkedWindowEntry.ParkingSpace>?) throws(WindowServerError) {
        let current: ParkedWindowEntry.ParkingSpace? =
            switch space {
            case .owned(let space)?, .retiring(let space)?: space
            case nil: nil
            }
        let held = Dictionary(grouping: entries.compactMap { entry in entry.placement.space.map { space in (space: space, entry: entry) } }, by: \.space)
        let candidates = Set(held.keys.filter { space in affected?.contains(space) ?? true }).union(current.map { space in [space] } ?? [])
        let session = held.isEmpty ? nil : try client.session()
        let failures = candidates.sorted { lhs, rhs in lhs.id < rhs.id }.compactMap { parking -> WindowServerError? in
            let isInUse = held[parking]?.contains { _, entry in entry.phase != .cleanupPending || isForeign(entry, to: session) } ?? false
            do throws(WindowServerError) {
                switch isInUse {
                case true: ()
                case false:
                    space = parking == current ? .retiring(parking) : space
                    try client.destroy(parking)
                    try update { entries in entries.removeAll { entry in entry.placement.space == parking } }
                    space = parking == current ? nil : space
                }
                return nil
            } catch { return error }
        }
        switch WindowServerError(failures) {
        case nil: ()
        case let failure?: throw failure
        }
    }

    // --- [VERIFICATION]

    private func isForeign(_ entry: ParkedWindowEntry, to session: Int32?) -> Bool { entry.identity.session != session && !client.hasExited(entry.identity) }

    private func requireIdentity(of entry: ParkedWindowEntry) throws(WindowServerError) {
        switch try client.window(entry.id)?.identity {
        case let live? where live == entry.identity: ()
        default: throw .absent
        }
    }

    private func requireMembership(of id: CGWindowID, to destination: SpaceRecord.ID?, excluding source: SpaceRecord.ID?, backend: skylight_space_backend) throws(WindowServerError) {
        switch client.membership(id, backend) {
        case let current? where (destination.map { Set(current) == [$0] } ?? current.contains(where: { $0 != 0 })) && (source.map { !current.contains($0) } ?? true): ()
        default: throw .unansweredMayHaveRun
        }
    }

    // --- [JOURNAL]

    private func loadPendingJournal(reloading: Bool = false) throws(WindowServerError) {
        switch (reloading || !journalLoaded, journal) {
        case (true, let journal?):
            switch Result(catching: journal.read) {
            case .success(let pending):
                entries = IdentifiedArray(entries.elements + (pending ?? [])) { existing, _ in existing }
                journalLoaded = true
            case .failure(.decoding(let reason, _)):
                _ = try WindowServerError.catching { try journal.remove() }
                journalLoaded = true
                throw .recoveryPending([WindowServerError(classifying: reason)])
            case .failure(let error): throw WindowServerError(classifying: error)
            }
        default: ()
        }
    }

    private func store(_ entry: ParkedWindowEntry) throws(WindowServerError) { try update { $0[id: entry.id] = entry } }

    private func update(_ change: (inout IdentifiedArrayOf<ParkedWindowEntry>) -> Void) throws(WindowServerError) {
        var updated = entries
        change(&updated)
        switch (updated == entries, journal) {
        case (false, let journal?): try WindowServerError.catching { try journal.write(updated.elements) }
        default: ()
        }
        entries = updated
    }
}

public struct LockScreenSpace: ~Copyable, Sendable {
    private let space: skylight_unmanaged_space

    public init(level: Int32 = 400) throws(WindowServerError) { space = try skylight_unmanaged_space.acquire(on: SkyLightRegistry.connectionID(), level: level) }

    public var spaceID: SpaceRecord.ID { .init(rawValue: space.space_id) }

    public static var isAvailable: Bool {
        switch Result(catching: { () throws(WindowServerError) in try SkyLightRegistry.connectionID() }) {
        case .success(let connection): skylight_unmanaged_space.isAvailable(on: connection)
        case .failure: false
        }
    }

    public func setVisible(_ isVisible: Bool) throws(WindowServerError) {
        try WindowServerError.check(setSkyLightSpacesVisibility(connection: space.connection, spaces: [space.space_id].span, visible: isVisible) ? .success : .cannotComplete)
    }

    public func bind(_ windowIDs: some Sequence<CGWindowID>) throws(WindowServerError) {
        let windows = windowIDs.filter { id in id != kCGNullWindowID }
        let backend: skylight_space_backend = space.bridged ? .fallback : .native
        let bound =
            windows.isEmpty
            || moveSkyLightWindows(connection: space.connection, to: space.space_id, windows: windows.span, options: 0x7, backend: backend)
                && windows.allSatisfy { id in
                    let memberships = copySkyLightWindowSpaces(connection: space.connection, windows: [id].span, options: 0x7, backend: backend) as? [NSNumber]
                    return memberships?.contains { membership in membership.uint64Value == space.space_id } == true
                }
        try WindowServerError.check(bound ? .success : .cannotComplete)
    }

    @MainActor public func bind(_ window: NSWindow) throws(WindowServerError) {
        switch CGWindowID(exactly: window.windowNumber) {
        case kCGNullWindowID, nil: throw .absent
        case let id?: try bind([id])
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension skylight_unmanaged_space {
    fileprivate static func acquire(on connection: Int32, level: Int32, options: UInt32 = 1, recoveryName: CFString? = nil) throws(WindowServerError) -> Self {
        var created = Self()
        let status = unsafe Self.create(connection: connection, options: options, level: level, recoveryName: recoveryName, space: &created)
        return switch (status, created.space_id) {
        case (.success, 1...): created
        case (.success, _): throw WindowServerError(CGError.failure)
        case (let failed, _): throw WindowServerError(failed)
        }
    }
}
