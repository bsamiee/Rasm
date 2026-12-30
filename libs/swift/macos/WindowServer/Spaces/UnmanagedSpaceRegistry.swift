internal import AccessibilityControl
public import AppKit
internal import ApplicationServices.HIServices
internal import Concurrency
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
    case automatic(level: Int32 = LockScreenSpace.defaultLevel, peek: Double = 1)
    case unmanagedSpace(level: Int32 = LockScreenSpace.defaultLevel)
    case offscreenCorner(peek: Double = 1)
}

public struct ParkedWindowEntry: Codable, Hashable, Identifiable, Sendable {
    public struct ParkingSpace: Codable, Hashable, Sendable {
        public let id: SpaceRecord.ID
        let token: UUID
        let bridged: Bool

        var backend: skylight_space_backend {
            switch bridged {
            case true: .fallback
            case false: .native
            }
        }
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
        case parking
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
    fileprivate var removalSubmitted: Bool?

    fileprivate init(id: CGWindowID, placement: Placement, originalFrame: CGRect, parkedAt: Date, identity: Identity, phase: Phase = .prepared) {
        (self.id, self.placement, self.originalFrame, self.parkedAt, self.identity, self.phase) = (id, placement, originalFrame, parkedAt, identity, phase)
    }
}

package struct UnmanagedSpaceClient: Sendable {
    struct Window: Sendable {
        let identity: ParkedWindowEntry.Identity
        let frame: CGRect
        var isSticky: Bool? = false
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
    var isManaged: (@Sendable (SpaceRecord.ID) throws(WindowServerError) -> Bool)?
    var moveToManagedSpace: @Sendable (CGWindowID, SpaceRecord.ID, pid_t) throws(WindowServerError) -> Void = { _, _, _ throws(WindowServerError) in throw .refused }

    func managedDestination(_ id: SpaceRecord.ID, on backend: skylight_space_backend) throws(WindowServerError) -> Bool {
        switch isManaged {
        case let classify?: try classify(id)
        case nil where spaceExists(id, backend) == true: false
        case nil: throw .unanswered
        }
    }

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
                        return Window(identity: .init(session: try session.get(), pid: process.pid, processStart: process.started, connection: owner), frame: record.bounds, isSticky: record.isSticky)
                    }
                case (nil, _): nil
                default: throw WindowServerError.unanswered
                }
            }, membership: { windowID, backend in SpaceRecord.membership(of: windowID, on: connection.sharedConnectionID, backend: backend) },
            spaceExists: { id, backend in SpaceRecord.presence(of: id, on: connection.sharedConnectionID, backend: backend) },
            owns: { space in copySkyLightSpaceName(connection: connection.sharedConnectionID, space: space.id.rawValue, backend: space.backend) as String? == space.token.uuidString },
            create: { level throws(WindowServerError) in
                let token = UUID()
                let created = try OwnedSpace(on: connection, kind: .unmanaged(level: level), recoveryName: token.uuidString as CFString).persist()
                return ParkedWindowEntry.ParkingSpace(id: created.id, token: token, bridged: created.backend == .fallback)
            },
            destroy: { space throws(WindowServerError) in
                try SpaceChange.checkSubmission(
                    destroySkyLightParkingSpace(connection: connection.sharedConnectionID, space: space.id.rawValue, backend: space.backend, recoveryName: space.token.uuidString as CFString))
            },
            move: { windowID, spaceID, backend throws(WindowServerError) in
                try connection.withQueryConnection { _ throws(WindowServerError) in
                    try SpaceChange.checkSubmission(
                        addSkyLightWindows(connection: connection.sharedConnectionID, to: spaceID.rawValue, windows: [windowID].span, membership: .replacing, backend: backend))
                }
            },
            remove: { windowID, spaceID, backend throws(WindowServerError) in
                try connection.withQueryConnection { _ throws(WindowServerError) in
                    try SpaceChange.checkSubmission(removeSkyLightWindows(connection: connection.sharedConnectionID, windows: [windowID].span, from: [spaceID.rawValue].span, backend: backend))
                }
            }, frame: connection.windowAccess.frame, write: { windowID, pid, frame throws(WindowServerError) in try connection.frameWriter.write(frame, to: windowID, pid: pid) },
            displays: { () throws(WindowServerError) in try WindowServerError.catching { try Display.ids().map(\.bounds) } },
            isManaged: { id throws(WindowServerError) in
                try connection.withQueryConnection { query throws(WindowServerError) in
                    switch try connection.transport.spacesForChange([id], on: query)[id]?.kind {
                    case .unmanaged?: false
                    case .desktop?, .fullscreen?: true
                    case nil: throw .unanswered
                    default: throw .refused
                    }
                }
            },
            moveToManagedSpace: { window, target, pid throws(WindowServerError) in
                try connection.withQueryConnection { _ throws(WindowServerError) in
                    try SpaceChange.checkSubmission(connection.transport.moveToManagedSpace(connection.sharedConnectionID, [window], target, pid == getpid()))
                }
            })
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
    private var pendingDestruction: Set<ParkedWindowEntry.ParkingSpace> = []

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
        case (let window?, var prior?) where window.identity == prior.identity && (prior.phase == .parking || prior.phase == .parked):
            try confirmParking(prior, pid: window.identity.pid, requiringSpace: requiringSpace)
            try requireIdentity(of: prior)
            prior.phase = .parked
            try store(prior)
            return prior
        case (let window?, let prior?) where window.identity == prior.identity && prior.phase == .prepared:
            switch prior.placement {
            case .offscreen: return try park(windowID, window: window, display: displayBounds, requiringSpace: requiringSpace)
            case .space, .displaced: throw .refused
            }
        case (let window?, let prior?) where client.hasExited(prior.identity):
            _ = try settle([prior], to: nil, includingOrphans: false)
            return try park(windowID, window: window, display: displayBounds, requiringSpace: requiringSpace)
        case (.some, .some): throw WindowServerError.refused
        case (let window?, nil): return try park(windowID, window: window, display: displayBounds, requiringSpace: requiringSpace)
        }
    }

    private func confirmParking(_ entry: ParkedWindowEntry, pid: pid_t, requiringSpace: Bool) throws(WindowServerError) {
        switch entry.placement {
        case .space(let space, let restore): try requireMembership(of: entry.id, to: space.id, excluding: restore, backend: space.backend)
        case .offscreen where requiringSpace: throw .refused
        case .offscreen(let hidden), .displaced(let hidden):
            switch try client.frame(entry.id, pid) {
            case let observed? where Self.matchesFrame(observed, hidden): ()
            case let observed: throw .readBack(observed.map(AttributeScalar.rect))
            }
        }
    }

    private func park(_ id: CGWindowID, window: UnmanagedSpaceClient.Window, display: CGRect, requiringSpace: Bool) throws(WindowServerError) -> ParkedWindowEntry {
        func prepare(_ placement: ParkedWindowEntry.Placement, original: CGRect) throws(WindowServerError) -> ParkedWindowEntry {
            let prior = ParkedWindowEntry(id: id, placement: placement, originalFrame: original, parkedAt: client.now(), identity: window.identity)
            try store(prior)
            try requireIdentity(of: prior)
            switch placement.space {
            case let owner? where !client.owns(owner): throw .unanswered
            default: break
            }
            var pending = prior
            pending.phase = .parking
            try store(pending)
            return prior
        }
        func inSpace(_ level: Int32) throws(WindowServerError) -> ParkedWindowEntry {
            let held: ParkedWindowEntry.ParkingSpace? =
                switch space {
                case .owned(let owned)?: owned
                case .retiring?: throw WindowServerError.refused
                case nil: nil
                }
            let backend = held?.backend ?? .preferred
            let original: SpaceRecord.ID =
                switch client.membership(id, backend) {
                case let spaces? where window.isSticky == false && spaces.count == 1 && spaces[0] != 0 && spaces[0] != held?.id: spaces[0]
                default: throw WindowServerError(CGError.notImplemented)
                }
            _ = try client.managedDestination(original, on: backend)
            let owner: ParkedWindowEntry.ParkingSpace =
                switch held {
                case let owned?: owned
                case nil: try client.create(level)
                }
            space = .owned(owner)
            let prior = try prepare(.space(owner, restore: original), original: window.frame)
            try submit(revertingTo: prior) { () throws(WindowServerError) in try client.move(id, owner.id, .preferred) }
            return prior
        }
        func offscreenPlan(_ peek: Double) throws(WindowServerError) -> ParkedWindowEntry {
            let frame =
                switch try client.frame(id, window.identity.pid) {
                case let observed? where observed.isFiniteNonEmpty: observed
                default: throw .unanswered
                }
            return try prepare(offscreen(frame, display: display, peek: peek), original: frame)
        }
        var entry =
            switch policy {
            case .offscreenCorner where requiringSpace: throw .refused
            case .offscreenCorner(let peek): try offscreenPlan(peek)
            case .unmanagedSpace(let level): try inSpace(level)
            case .automatic(let level, let peek):
                switch Result(catching: { () throws(WindowServerError) in try inSpace(level) }) {
                case .success(let native): native
                case .failure(.windowServer(let status)) where !requiringSpace && status.code == .notImplemented: try offscreenPlan(peek)
                case .failure(let error): throw error
                }
            }
        switch entry.placement {
        case .space(let space, let restore): try requireMembership(of: id, to: space.id, excluding: restore, backend: space.backend)
        case .offscreen(let hidden), .displaced(let hidden):
            let written = try write(hidden, revertingTo: entry)
            switch written {
            case let frame where Self.matchesFrame(frame, hidden): entry.placement = .offscreen(frame: frame)
            default: throw .readBack(.rect(written))
            }
        }
        try requireIdentity(of: entry)
        entry.phase = .parked
        try store(entry)
        return entry
    }

    private func offscreen(_ frame: CGRect, display: CGRect, peek: Double) throws(WindowServerError) -> ParkedWindowEntry.Placement {
        let inset =
            switch peek {
            case let peek where peek.isFinite && frame.isFiniteNonEmpty && display.isFiniteNonEmpty: max(0, peek)
            default: throw WindowServerError.invalidValue(.rect(frame))
            }
        let others = try client.displays().filter { bounds in bounds != display }
        let corner = CGRect(origin: CGPoint(x: display.maxX - inset, y: display.maxY - inset), size: frame.size)
        let centered = CGRect(origin: CGPoint(x: display.midX - frame.width / 2, y: display.midY - frame.height / 2), size: frame.size)
        let hidden = others.first { $0.intersects(corner) }.map { _ in centered.parked(beyond: .right, of: display, peek: inset, avoiding: others) } ?? corner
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
        try loadPendingJournal()
        return try settle(entries[id: windowID].map { [$0] } ?? [], to: targetSpaceID, includingOrphans: false).first
    }

    public func recoverPendingJournal() throws(WindowServerError) -> [ParkedWindowEntry] {
        try loadPendingJournal(reloading: true)
        return try settle(entries.elements, to: nil)
    }

    @discardableResult public func reconcileSpaces() throws(WindowServerError) -> [ParkedWindowEntry] {
        let missing = Set(entries.compactMap(\.placement.space)).filter { parking in client.spaceExists(parking.id, parking.backend) == false }
        let settled = try entries.elements.filter { entry throws(WindowServerError) in
            switch entry.placement.space {
            case let parking? where missing.contains(parking):
                let observed = try client.window(entry.id)
                return observed == nil || observed?.identity != entry.identity || client.membership(entry.id, parking.backend)?.contains { id in id != 0 && id != parking.id } == true
            case .some, nil: return false
            }
        }
        try update { journal in settled.forEach { entry in journal[id: entry.id] = nil } }
        try release(affected: missing)
        return settled
    }

    public func shutdown() throws(WindowServerError) { _ = try settle(entries.elements, to: nil) }

    private func settle(_ pending: [ParkedWindowEntry], to destination: SpaceRecord.ID?, includingOrphans: Bool = true) throws(WindowServerError) -> [ParkedWindowEntry] {
        let session = try pending.first.map { _ throws(WindowServerError) in try client.session() }
        let affected: Set<ParkedWindowEntry.ParkingSpace>? =
            switch includingOrphans {
            case true: nil
            case false: Set(pending.compactMap(\.placement.space))
            }
        do throws(WindowServerError) {
            return try WindowServerError.withCleanup { () throws(WindowServerError) in
                try pending.mapCollectingErrors { entry throws(WindowServerError) -> ParkedWindowEntry? in
                    switch entry.phase {
                    case _ where isForeign(entry, to: session): throw .refused
                    case _ where entry.identity.session != session && entry.placement.space.map(client.owns) != true:
                        try update { entries in entries[id: entry.id] = nil }
                        return nil
                    case .cleanupPending: return nil
                    case .prepared, .parking, .parked, .restoring:
                        let restored = try restore(entry, to: destination)
                        let remainder = entry.placement.space.flatMap { space -> ParkedWindowEntry? in
                            let peer = entries.first { $0.id != entry.id && $0.identity.session == session && $0.placement.space == space && $0.phase != .cleanupPending }
                            switch peer {
                            case .some: return nil
                            case nil:
                                var cleanup = entry
                                cleanup.phase = .cleanupPending
                                return cleanup
                            }
                        }
                        try update { entries in entries[id: entry.id] = remainder }
                        return restored
                    }
                }.compactMap(\.self)
            } cleanup: { () throws(WindowServerError) in
                try release(affected: affected)
            }
        } catch { throw .recoveryPending(error.errors) }
    }

    private func restore(_ entry: ParkedWindowEntry, to destination: SpaceRecord.ID?) throws(WindowServerError) -> ParkedWindowEntry? {
        let identity = entry.identity
        let window: UnmanagedSpaceClient.Window
        switch try client.window(entry.id) {
        case let live? where live.identity == identity: window = live
        default: return nil
        }
        var restoring = entry
        func restoreFrame(from source: CGRect, observed: CGRect?) throws(WindowServerError) {
            switch (entry.phase, observed) {
            case (.parking, let frame?) where Self.matchesFrame(frame, entry.originalFrame): throw .unansweredMayHaveRun
            case (_, let frame?) where Self.matchesFrame(frame, entry.originalFrame): return
            case (.restoring, _): throw .unansweredMayHaveRun
            case (_, let frame?) where Self.matchesFrame(frame, source):
                try requireIdentity(of: entry)
                restoring.phase = .restoring(space: nil)
                try store(restoring)
                switch try write(entry.originalFrame, revertingTo: entry) {
                case let written where Self.matchesFrame(written, entry.originalFrame): ()
                case let written where written.isFiniteNonEmpty: throw .readBack(.rect(written))
                default: throw .unansweredMayHaveRun
                }
            case (.prepared, let frame?) where frame.isFiniteNonEmpty: throw .readBack(.rect(frame))
            case (.prepared, _): throw .unanswered
            default: throw .unansweredMayHaveRun
            }
        }
        switch entry.placement {
        case .displaced(let source): try restoreFrame(from: source, observed: window.frame)
        case .offscreen where entry.phase == .prepared: return entry
        case .offscreen(let hidden): try restoreFrame(from: hidden, observed: client.frame(entry.id, identity.pid))
        case .space(let space, let original):
            let target = destination ?? original
            let present: [SpaceRecord.ID]?
            switch entry.phase {
            case .restoring(let requested):
                try requireMembership(of: entry.id, to: requested, excluding: space.id, backend: space.backend)
                try requireIdentity(of: entry)
                return entry
            case .parking:
                try requireMembership(of: entry.id, to: space.id, excluding: original, backend: space.backend)
                present = [space.id]
            case .prepared, .parked, .cleanupPending: present = client.membership(entry.id, space.backend)
            }
            switch (target, present) {
            case (space.id, _), (0?, _): throw .refused
            case (_, nil): throw .unanswered
            case (_, let membership?) where membership.contains(0): throw .unanswered
            case (_, let membership?) where membership.contains(space.id):
                let managed =
                    switch target {
                    case _ where !client.owns(space): throw WindowServerError.refused
                    case let id? where membership == [space.id]: try client.managedDestination(id, on: space.backend)
                    case nil where membership.contains(where: { $0 != space.id && $0 != 0 }): false
                    default: throw WindowServerError.unanswered
                    }
                try requireIdentity(of: entry)
                restoring.phase = .restoring(space: target)
                try store(restoring)
                try submit(revertingTo: entry) { () throws(WindowServerError) in
                    switch target {
                    case let target? where managed: try client.moveToManagedSpace(entry.id, target, identity.pid)
                    case let target?: try client.move(entry.id, target, .preferred)
                    case nil: try client.remove(entry.id, space.id, .preferred)
                    }
                }
                try requireMembership(of: entry.id, to: target, excluding: space.id, backend: space.backend)
            case (_, let membership?) where target.map({ Set(membership) == [$0] }) ?? membership.contains(where: { $0 != 0 }): ()
            default: throw .unansweredMayHaveRun
            }
        }
        try requireIdentity(of: entry)
        return entry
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
        let session = try held.keys.first.map { _ throws(WindowServerError) in try client.session() }
        let unused = candidates.filter { parking in held[parking]?.contains { _, entry in entry.phase != .cleanupPending || isForeign(entry, to: session) } != true }
        _ = try unused.sorted { lhs, rhs in lhs.id < rhs.id }.mapCollectingErrors { parking throws(WindowServerError) in
            space =
                switch current {
                case parking: .retiring(parking)
                default: space
                }
            let cleanup = held[parking]?.first?.entry
            switch client.spaceExists(parking.id, parking.backend) {
            case false?: break
            case _ where pendingDestruction.contains(parking) || cleanup?.removalSubmitted == true: try SpaceChange.wait { client.spaceExists(parking.id, parking.backend) == false }
            case true? where client.owns(parking):
                _ = try cleanup.map { prior throws(WindowServerError) in
                    var submitted = prior
                    submitted.removalSubmitted = true
                    try store(submitted)
                }
                try submit(revertingTo: cleanup) { () throws(WindowServerError) in try client.destroy(parking) }
                pendingDestruction.insert(parking)
                try SpaceChange.wait { client.spaceExists(parking.id, parking.backend) == false }
            default: throw .unanswered
            }
            try update { entries in entries.removeAll { entry in entry.placement.space == parking } }
            pendingDestruction.remove(parking)
            space =
                switch current {
                case parking: nil
                default: space
                }
        }
    }

    // --- [SETTLEMENT]

    private func write(_ frame: CGRect, revertingTo prior: ParkedWindowEntry) throws(WindowServerError) -> CGRect {
        func mayHaveMoved(_ failure: WindowServerError) -> Bool {
            switch failure.cause {
            case .unanswered, .unansweredMayHaveRun, .readBack, .recoveryPending: true
            case .aggregate(let failures): failures.contains(where: mayHaveMoved)
            case .accessibility(let status): status.code == .cannotComplete
            case .windowServer(let status): status.code == .cannotComplete
            default: false
            }
        }
        do throws(WindowServerError) { return try client.write(prior.id, prior.identity.pid, frame) } catch where !mayHaveMoved(error) {
            let cause = error
            do throws(WindowServerError) { try store(prior) } catch { throw cause.adding([error]) }
            throw cause
        }
    }

    private func submit(revertingTo prior: ParkedWindowEntry?, _ operation: () throws(WindowServerError) -> Void) throws(WindowServerError) {
        do throws(WindowServerError) { try operation() } catch .unansweredMayHaveRun {} catch .windowServer(let status) where status.code == .cannotComplete {} catch {
            let cause = error
            do throws(WindowServerError) { _ = try prior.map(store) } catch { throw cause.adding([error]) }
            throw cause
        }
    }

    private func isForeign(_ entry: ParkedWindowEntry, to session: Int32?) -> Bool { entry.identity.session != session && !client.hasExited(entry.identity) }

    private func requireIdentity(of entry: ParkedWindowEntry) throws(WindowServerError) {
        switch try client.window(entry.id)?.identity {
        case let live? where live == entry.identity: ()
        default: throw .absent
        }
    }

    private func requireMembership(of id: CGWindowID, to destination: SpaceRecord.ID?, excluding source: SpaceRecord.ID?, backend: skylight_space_backend) throws(WindowServerError) {
        try SpaceChange.wait {
            client.membership(id, backend).map { current in !current.contains(0) && (destination.map { Set(current) == [$0] } ?? !current.isEmpty) && (source.map { !current.contains($0) } ?? true) }
                == true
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
    public static var defaultLevel: Int32 { sls_space_notification_center_at_screen_lock_absolute_level() }
    private let space: skylight_owned_space

    public init(level: Int32 = Self.defaultLevel) throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        let connection = try ServerTransport.connectionID()
        var created = skylight_owned_space()
        try SpaceChange.checkSubmission(
            unsafe skylight_owned_space.createUnmanaged(connection: connection, level: level, values: [:] as CFDictionary, recoveryName: nil, requiresBinding: true, space: &created))
        try created.confirm(kind: .unmanaged(level: level))
        space = created
    }

    public var spaceID: SpaceRecord.ID { .init(rawValue: space.space_id) }

    public static var isAvailable: Bool { (try? ServerTransport.connectionID()).map(skylight_owned_space.unmanagedIsAvailable(on:)) ?? false }

    public func setVisible(_ isVisible: Bool) throws(WindowServerError) { try ServerTransport.live.submitVisibility(isVisible, for: [spaceID], on: space.connection) }

    public func bind(_ windowIDs: some Sequence<CGWindowID>) throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        let windows = windowIDs.filter { id in id != kCGNullWindowID }
        let (connection, id, backend) = (space.connection, spaceID, space.backend)
        switch windows {
        case []: return
        default:
            try SpaceChange.checkSubmission(addSkyLightWindows(connection: connection, to: id.rawValue, windows: windows.span, membership: .replacing, backend: .preferred), awaitingObservation: true)
        }
        try SpaceChange.wait { windows.allSatisfy { window in SpaceRecord.membership(of: window, on: connection, backend: backend) == [id] } }
    }

    @MainActor public func bind(_ window: NSWindow) throws(WindowServerError) {
        switch CGWindowID(exactly: window.windowNumber) {
        case kCGNullWindowID, nil: throw .absent
        case let id?:
            let candidate = ServerTransport.windows(.ids([id]), excludingDesktopElements: false, reading: [], on: space.connection)?.first
            switch candidate {
            case let record?
            where record.id == id && record.ownerPID == getpid() && record.ownerConnection == space.connection && record.bounds.applying(.quartzToAppKit).integral == window.frame.integral
                && Int(record.level) == window.level.rawValue:
                try bind([id])
            default: throw .absent
            }
        }
    }
}
