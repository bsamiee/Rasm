package import AppKit
package import CoreGraphics
internal import CasePathsCore
internal import Darwin
internal import Desktop
package import Encoding
internal import Files
package import Foundation
package import IdentifiedCollections
internal import PrivateSPI
internal import Processes
internal import Synchronization
package import System

// --- [TYPES] ---------------------------------------------------------------------------

package enum ParkPolicy: Equatable, Sendable {
    case automatic(level: Int32 = 400, peek: Double = 1)
    case unmanagedSpace(level: Int32 = 400)
    case offscreenCorner(peek: Double = 1)
}

// --- [MODELS] --------------------------------------------------------------------------

package struct ParkedWindowEntry: Codable, Hashable, Identifiable, Sendable {
    package enum Placement: Codable, Hashable, Sendable {
        case space(id: UInt64, restore: UInt64?)
        case offscreen(frame: CGRect)

        fileprivate var parkSpaceID: UInt64? {
            switch self {
            case .space(let id, _): id
            case .offscreen: nil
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
        case restoring(space: UInt64?)
        case cleanupPending
    }

    package let id: CGWindowID
    package fileprivate(set) var placement: Placement
    package let originalFrame: CGRect
    package let parkedAt: Date
    fileprivate let identity: Identity?
    fileprivate var phase: Phase

    private enum CodingKeys: String, CodingKey { case id, placement, originalFrame, parkedAt, identity, phase }

    private enum LegacyKey: String, CodingKey { case windowID, parkSpaceID, restoreSpaceID, parkedFrame }

    fileprivate init(id: CGWindowID, placement: Placement, originalFrame: CGRect, parkedAt: Date, identity: Identity?, phase: Phase = .prepared) {
        (self.id, self.placement, self.originalFrame, self.parkedAt, self.identity, self.phase) = (id, placement, originalFrame, parkedAt, identity, phase)
    }

    package init(from decoder: any Decoder) throws {
        let row = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKey.self)
        let id = try row.decodeIfPresent(CGWindowID.self, forKey: .id) ?? legacy.decode(CGWindowID.self, forKey: .windowID)
        let placement: Placement =
            switch try (row.decodeIfPresent(Placement.self, forKey: .placement), legacy.decodeIfPresent(UInt64.self, forKey: .parkSpaceID)) {
            case (let current?, _): current
            case (nil, let space?): try .space(id: space, restore: legacy.decodeIfPresent(UInt64.self, forKey: .restoreSpaceID))
            case (nil, nil): try .offscreen(frame: legacy.decode(CGRect.self, forKey: .parkedFrame))
            }
        self.init(
            id: id, placement: placement, originalFrame: try row.decode(CGRect.self, forKey: .originalFrame), parkedAt: try row.decode(Date.self, forKey: .parkedAt),
            identity: try row.decodeIfPresent(Identity.self, forKey: .identity), phase: try row.decodeIfPresent(Phase.self, forKey: .phase) ?? .prepared)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct UnmanagedSpaceClient: Sendable {
    struct Window: Sendable {
        let identity: ParkedWindowEntry.Identity
        let frame: CGRect
    }

    struct Space: Sendable {
        let id: UInt64
        let destroy: @Sendable () throws(DomainError<WindowServerReason>) -> Void
    }

    var session: @Sendable () throws(DomainError<WindowServerReason>) -> Int32
    var window: @Sendable (CGWindowID) throws(DomainError<WindowServerReason>) -> Window?
    var membership: @Sendable (CGWindowID) -> [UInt64]?
    var spaceExists: @Sendable (UInt64) -> Bool? = { _ in nil }
    var create: @Sendable (Int32) throws(DomainError<WindowServerReason>) -> Space
    var move: @Sendable (CGWindowID, UInt64) throws(DomainError<WindowServerReason>) -> Void
    var remove: @Sendable (CGWindowID, UInt64) throws(DomainError<WindowServerReason>) -> Void
    var frame: @Sendable (CGWindowID, pid_t) throws(DomainError<WindowServerReason>) -> CGRect?
    var write: @Sendable (CGWindowID, pid_t, CGRect) throws(DomainError<WindowServerReason>) -> CGRect
    var displays: @Sendable () throws(DomainError<WindowServerReason>) -> [CGRect] = { [] }
    var now: @Sendable () -> Date = Date.init

    package static func live(_ connection: ServerConnection, accessor: AXWindowAccess) -> Self {
        let writer = FrameWriter(accessor: accessor, policy: FrameWritePolicy(verifyReadBack: true))
        let session = Result { () throws(DomainError<WindowServerReason>) -> Int32 in
            try DomainError<WindowServerReason>.catching(subject: "window parking session") { try audit_token_to_asid(ProcessInstance.current().auditToken()) }
        }
        return Self(
            session: { () throws(DomainError<WindowServerReason>) in try session.get() },
            window: { windowID throws(DomainError<WindowServerReason>) in
                let subject = "identity of window \(windowID)"
                let record = connection.window(id: windowID, reading: [])
                return switch (record, record?.ownerConnection) {
                case let (record?, owner?) where owner > 0 && record.ownerPID > 0:
                    try DomainError<WindowServerReason>.catching(subject: subject) {
                        let process = try ProcessInstance(of: record.ownerPID)
                        return Window(identity: .init(session: try session.get(), pid: process.pid, processStart: process.started, connection: owner), frame: record.bounds)
                    }
                case (nil, _) where SkyLightRegistry.publicWindows([windowID])?.isEmpty == true: nil
                default: throw DomainError<WindowServerReason>(subject: subject, reason: .unanswered)
                }
            },
            membership: { windowID in (copySkyLightWindowSpaces(connection: connection.sharedConnectionID, windows: [windowID].span, options: 0x7, backend: .native) as? [NSNumber])?.map(\.uint64Value)
            },
            spaceExists: { spaceID in
                var exists = false
                return unsafe skyLightSpaceExists(on: connection.sharedConnectionID, space: spaceID, exists: &exists) == .success ? exists : nil
            },
            create: { level throws(DomainError<WindowServerReason>) in
                let space = try LockScreenSpace(connectionID: connection.sharedConnectionID, level: level, requiresDirect: true)
                let id = space.spaceID
                let owner = ParkingSpaceOwner(space)
                return Space(id: id, destroy: owner.destroy)
            },
            move: { windowID, spaceID throws(DomainError<WindowServerReason>) in
                try DomainError<WindowServerReason>.check(
                    moveSkyLightWindows(connection: connection.sharedConnectionID, to: spaceID, windows: [windowID].span, options: 0x7, backend: .native) ? .success : .cannotComplete,
                    subject: "SLSSpaceAddWindowsAndRemoveFromSpaces(\(windowID), \(spaceID))")
            },
            remove: { windowID, spaceID throws(DomainError<WindowServerReason>) in
                try DomainError<WindowServerReason>.check(
                    removeSkyLightWindows(connection: connection.sharedConnectionID, windows: [windowID].span, from: [spaceID].span, backend: .native) ? .success : .cannotComplete,
                    subject: "SLSRemoveWindowsFromSpaces(\(windowID), \(spaceID))")
            }, frame: accessor.frame, write: { windowID, pid, frame throws(DomainError<WindowServerReason>) in try writer.write(frame, to: windowID, pid: pid) },
            displays: { () throws(DomainError<WindowServerReason>) in try DomainError<WindowServerReason>.catching(subject: "active displays") { try Display.ids().map(CGDisplayBounds) } })
    }
}

private final class ParkingSpaceOwner: Sendable {
    private let space: Mutex<LockScreenSpace>

    init(_ space: consuming LockScreenSpace) { self.space = Mutex(space) }

    deinit { space.withLock { $0.relinquish() } }

    func destroy() throws(DomainError<WindowServerReason>) { try space.withLock { space throws(DomainError<WindowServerReason>) in try space.destroy() } }
}

package final class UnmanagedSpaceRegistry: Sendable {
    // --- [STATE]

    private enum ParkingSpace {
        case owned(UnmanagedSpaceClient.Space)
        case retiring(UnmanagedSpaceClient.Space)
        case destroyed(UInt64)

        var id: UInt64 {
            switch self {
            case .owned(let space), .retiring(let space): space.id
            case .destroyed(let id): id
            }
        }
    }

    private struct State {
        var space: ParkingSpace?
        var entries: IdentifiedArrayOf<ParkedWindowEntry> = []
    }

    private let client: UnmanagedSpaceClient
    private let policy: ParkPolicy
    private let journal: AtomicJournal<ParkedWindowEntry>?
    private let state = Mutex(State())

    package var parked: IdentifiedArrayOf<ParkedWindowEntry> { state.withLock { $0.entries.filter { entry in entry.phase == .parked } } }

    // --- [INITIALIZATION]

    package init(client: UnmanagedSpaceClient, policy: ParkPolicy = .automatic(), stateDirectory: FilePath? = nil) {
        self.client = client
        self.policy = policy
        journal = stateDirectory.map { directory in
            AtomicJournal(
                path: directory.appending("spaces-journal.json"), encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes], dateEncodingStrategy: .iso8601),
                decoder: JSONDecoder(dateDecodingStrategy: .iso8601))
        }
    }

    deinit {
        let emptyOwner: UnmanagedSpaceClient.Space? = state.withLock { current in
            switch current.space {
            case let .owned(owner)?, let .retiring(owner)?: current.entries.contains(where: { $0.placement.parkSpaceID == owner.id }) ? nil : owner
            default: nil
            }
        }
        _ = emptyOwner.map { owner in Result(catching: owner.destroy) }
    }

    // --- [PARKING]

    package func park(windowID: CGWindowID, displayBounds: CGRect) throws(DomainError<WindowServerReason>) -> ParkedWindowEntry {
        try state.withLock { current throws(DomainError<WindowServerReason>) -> ParkedWindowEntry in
            switch current.space {
            case .some(.retiring), .some(.destroyed): try release(in: &current, affected: [])
            case .some(.owned), nil: ()
            }
            let window = try client.window(windowID)
            switch (window, current.entries[id: windowID]) {
            case (nil, _): throw DomainError<WindowServerReason>(subject: "window \(windowID)", reason: .absent)
            case let (window?, prior?) where window.identity == prior.identity && prior.phase == .parked:
                try confirmParking(prior, pid: window.identity.pid)
                return prior
            case (.some, .some): throw DomainError<WindowServerReason>(subject: "pending parking recovery of window \(windowID)", reason: .refused)
            case let (window?, nil): return try park(windowID, window: window, display: displayBounds, in: &current)
            }
        }
    }

    private func park(_ id: CGWindowID, window: UnmanagedSpaceClient.Window, display: CGRect, in state: inout State) throws(DomainError<WindowServerReason>) -> ParkedWindowEntry {
        let placement: ParkedWindowEntry.Placement
        switch policy {
        case .offscreenCorner(let peek): placement = try offscreen(window.frame, display: display, peek: peek)
        case .unmanagedSpace(let level): placement = try nativePlacement(of: id, level: level, in: &state)
        case .automatic(let level, let peek):
            placement =
                switch Result(catching: { () throws(DomainError<WindowServerReason>) in try nativePlacement(of: id, level: level, in: &state) }) {
                case .success(let native): native
                case .failure(let error) where error.reason.is(\.windowServer): try offscreen(window.frame, display: display, peek: peek)
                case .failure(let error): throw error
                }
        }
        let original: CGRect =
            switch placement {
            case .space: window.frame
            case .offscreen: try client.frame(id, window.identity.pid) ?? window.frame
            }
        var entry = ParkedWindowEntry(id: id, placement: placement, originalFrame: original, parkedAt: client.now(), identity: window.identity)
        try store(entry, in: &state)
        try requireIdentity(of: entry)
        switch placement {
        case .space(let space, let restore):
            try client.move(id, space)
            try requireMembership(of: id, to: space, excluding: restore)
        case .offscreen(let hidden): entry.placement = try .offscreen(frame: client.write(id, window.identity.pid, hidden))
        }
        try requireIdentity(of: entry)
        entry.phase = .parked
        try store(entry, in: &state)
        return entry
    }

    private func nativePlacement(of id: CGWindowID, level: Int32, in state: inout State) throws(DomainError<WindowServerReason>) -> ParkedWindowEntry.Placement {
        switch client.membership(id) {
        case let spaces? where spaces.count == 1 && spaces[0] != 0:
            let owner =
                switch state.space {
                case .some(.owned(let owned)): owned
                case .some(.retiring), .some(.destroyed): throw DomainError<WindowServerReason>(subject: "parking Space cleanup", reason: .refused)
                case nil: try client.create(level)
                }
            state.space = .owned(owner)
            return .space(id: owner.id, restore: spaces[0])
        default: throw .init(CGError.notImplemented, subject: "resolve unique restore Space of window \(id)")
        }
    }

    private func offscreen(_ frame: CGRect, display: CGRect, peek: Double) throws(DomainError<WindowServerReason>) -> ParkedWindowEntry.Placement {
        let inset = try
            (frame.isFiniteNonEmpty && display.isFiniteNonEmpty && peek.isFinite
            ? .success(max(0, peek)) : Result<Double, DomainError<WindowServerReason>>.failure(.init(subject: "offscreen parking geometry", reason: .invalidValue(.rect(frame))))).get()
        let others = try client.displays().filter { bounds in bounds != display }
        let corner = CGRect(origin: CGPoint(x: display.maxX - inset, y: display.maxY - inset), size: frame.size)
        let centered = CGRect(origin: CGPoint(x: display.midX - frame.width / 2, y: display.midY - frame.height / 2), size: frame.size)
        let hidden = others.contains { $0.intersects(corner) } ? centered.parked(beyond: .right, of: display, peek: inset, avoiding: others) : corner
        return switch others.first(where: { $0.intersection(hidden).isFiniteNonEmpty }) {
        case .some: throw .init(subject: "offscreen parking overlaps another display", reason: .refused)
        case nil: .offscreen(frame: hidden)
        }
    }

    // --- [RECOVERY]

    package func unpark(windowID: CGWindowID, targetSpaceID: UInt64? = nil) throws(DomainError<WindowServerReason>) -> ParkedWindowEntry? {
        try state.withLock { current throws(DomainError<WindowServerReason>) in
            try settle(current.entries[id: windowID].map { [$0] } ?? [], to: targetSpaceID, in: &current, includingOrphans: false).first
        }
    }

    package func recoverPendingJournal() throws(DomainError<WindowServerReason>) -> [ParkedWindowEntry] {
        try state.withLock { current throws(DomainError<WindowServerReason>) in
            let pending = try journal.map { journal throws(DomainError<WindowServerReason>) in try DomainError<WindowServerReason>.catching(subject: journal.path.string) { try journal.load() } } ?? []
            current.entries = IdentifiedArray(current.entries.elements + pending) { existing, _ in existing }
            return try settle(current.entries.elements, to: nil, in: &current)
        }
    }

    package func shutdown() throws(DomainError<WindowServerReason>) {
        try state.withLock { current throws(DomainError<WindowServerReason>) in _ = try settle(current.entries.elements, to: nil, in: &current) }
    }

    private func settle(_ pending: [ParkedWindowEntry], to destination: UInt64?, in state: inout State, includingOrphans: Bool = true) throws(DomainError<WindowServerReason>) -> [ParkedWindowEntry] {
        let session = try (pending.isEmpty ? nil : client.session())
        let results = pending.map { entry in
            Result { () throws(DomainError<WindowServerReason>) -> ParkedWindowEntry? in
                switch (entry.identity, entry.phase) {
                case (nil, _):
                    try update(in: &state) { $0[id: entry.id] = nil }
                    return nil
                case let (identity?, _) where identity.session != session:
                    try update(in: &state) { $0[id: entry.id] = nil }
                    return nil
                case (.some, .cleanupPending): return nil
                case let (identity?, _):
                    let restored = try restore(entry, identity: identity, to: destination, in: &state)
                    switch entry.placement {
                    case .space:
                        var cleanup = entry
                        cleanup.phase = .cleanupPending
                        try store(cleanup, in: &state)
                    default: try update(in: &state) { $0[id: entry.id] = nil }
                    }
                    return restored ? entry : nil
                }
            }
        }
        let affected = includingOrphans ? nil : Set(pending.compactMap(\.placement.parkSpaceID))
        let cleanup = Result { () throws(DomainError<WindowServerReason>) -> ParkedWindowEntry? in
            try release(in: &state, affected: affected)
            return nil
        }
        let failures = (results + [cleanup]).compactMap { outcome -> DomainError<WindowServerReason>? in
            switch outcome {
            case .failure(let error): error
            case .success: nil
            }
        }
        return switch failures {
        case []: results.compactMap { try? $0.get() }
        default: throw .init(subject: "settle parked windows", reason: .attempts(failures))
        }
    }

    private func restore(_ entry: ParkedWindowEntry, identity: ParkedWindowEntry.Identity, to destination: UInt64?, in state: inout State) throws(DomainError<WindowServerReason>) -> Bool {
        switch try client.window(entry.id)?.identity {
        case identity: break
        default: return false
        }
        let subject = "restore window \(entry.id)"
        var restoring = entry
        switch entry.placement {
        case .space(let space, let original):
            let target =
                switch entry.phase {
                case .restoring(let requested): requested
                case .prepared, .parked, .cleanupPending: destination ?? original
                }
            switch (target, client.membership(entry.id)) {
            case (space, _): throw .init(subject: subject, reason: .refused)
            case (_, nil): throw .init(subject: subject, reason: .unanswered)
            case let (_, membership?) where membership.contains(space):
                restoring.phase = .restoring(space: target)
                try store(restoring, in: &state)
                try requireIdentity(of: entry)
                switch target {
                case let target?: try client.move(entry.id, target)
                case nil: try client.remove(entry.id, space)
                }
                try requireMembership(of: entry.id, to: target, excluding: space)
            case let (_, membership?) where (target.map { Set(membership) == [$0] } ?? true) && (entry.phase != .prepared || client.spaceExists(space) == false): ()
            default: throw .init(subject: subject, reason: .unansweredMayHaveRun)
            }
        case .offscreen(let hidden):
            switch try client.frame(entry.id, identity.pid) {
            case hidden:
                restoring.phase = .restoring(space: nil)
                try store(restoring, in: &state)
                try requireIdentity(of: entry)
                _ = try client.write(entry.id, identity.pid, entry.originalFrame)
            case entry.originalFrame where entry.phase != .prepared: ()
            default: throw .init(subject: subject, reason: .unansweredMayHaveRun)
            }
        }
        try requireIdentity(of: entry)
        return true
    }

    private func confirmParking(_ entry: ParkedWindowEntry, pid: pid_t) throws(DomainError<WindowServerReason>) {
        switch entry.placement {
        case .space(let id, let restore): try requireMembership(of: entry.id, to: id, excluding: restore)
        case .offscreen(let hidden):
            switch try client.frame(entry.id, pid) {
            case hidden: ()
            case let observed: throw .init(subject: "parked frame of window \(entry.id)", reason: .readBack(observed.map(AttributeValue.Scalar.rect)))
            }
        }
    }

    private func requireIdentity(of entry: ParkedWindowEntry) throws(DomainError<WindowServerReason>) {
        switch try client.window(entry.id)?.identity {
        case let live? where live == entry.identity: ()
        default: throw .init(subject: "identity of window \(entry.id)", reason: .absent)
        }
    }

    private func requireMembership(of id: CGWindowID, to destination: UInt64?, excluding source: UInt64? = nil) throws(DomainError<WindowServerReason>) {
        switch client.membership(id) {
        case let current? where (destination.map { Set(current) == [$0] } ?? true) && (source.map { !current.contains($0) } ?? true): ()
        default: throw .init(subject: "membership of window \(id)", reason: .unansweredMayHaveRun)
        }
    }

    private func release(in state: inout State, affected: Set<UInt64>?) throws(DomainError<WindowServerReason>) {
        switch state.space {
        case let .owned(owner)? where !state.entries.contains(where: { $0.placement.parkSpaceID == owner.id && $0.phase != .cleanupPending }): state.space = .retiring(owner)
        case .some, nil: ()
        }
        switch state.space {
        case let .retiring(owner)?:
            try owner.destroy()
            state.space = .destroyed(owner.id)
        case .some, nil: ()
        }
        _ = try state.space.map { space throws(DomainError<WindowServerReason>) in
            try update(in: &state) { entries in entries.removeAll { $0.placement.parkSpaceID == space.id && $0.phase == .cleanupPending } }
            state.space =
                switch space {
                case .owned, .retiring: space
                case .destroyed: nil
                }
        }
        let orphans = Set(state.entries.filter { $0.phase == .cleanupPending }.compactMap(\.placement.parkSpaceID)).filter { affected?.contains($0) ?? true }.sorted()
        let absent = Set(orphans.filter { client.spaceExists($0) == false })
        try update(in: &state) { entries in entries.removeAll { entry in entry.phase == .cleanupPending && entry.placement.parkSpaceID.map(absent.contains) == true } }
        switch orphans.filter({ !absent.contains($0) }) {
        case []: ()
        case let unowned: throw .init(subject: "ownership of parking Spaces \(unowned)", reason: .refused)
        }
    }

    // --- [JOURNAL]

    private func store(_ entry: ParkedWindowEntry, in state: inout State) throws(DomainError<WindowServerReason>) { try update(in: &state) { $0[id: entry.id] = entry } }

    private func update(in state: inout State, _ change: (inout IdentifiedArrayOf<ParkedWindowEntry>) -> Void) throws(DomainError<WindowServerReason>) {
        var updated = state.entries
        change(&updated)
        _ = try (updated == state.entries ? nil : journal).map { journal throws(DomainError<WindowServerReason>) in
            try DomainError<WindowServerReason>.catching(subject: journal.path.string) { try journal.save(updated.elements) }
        }
        state.entries = updated
    }
}

package struct LockScreenSpace: ~Copyable, Sendable {
    private var space: SkyLightUnmanagedSpace

    package var spaceID: UInt64 { space.id }

    package init(connectionID: Int32? = nil, level: Int32 = 400, options: UInt32 = 1, requiresDirect: Bool = false) throws(DomainError<WindowServerReason>) {
        var created = SkyLightUnmanagedSpace()
        let status = unsafe SkyLightUnmanagedSpace.create(connection: try SkyLightRegistry.connectionID(connectionID), options: options, level: level, requiresDirect: requiresDirect, space: &created)
        space =
            switch (status, created.id) {
            case (.success, 1...): created
            case (.success, _): throw DomainError<WindowServerReason>(CGError.failure, subject: "SLSSpaceCreate")
            case (let failed, _): throw DomainError<WindowServerReason>(failed, subject: "SLSSpaceCreate")
            }
    }

    fileprivate mutating func destroy() throws(DomainError<WindowServerReason>) { try DomainError<WindowServerReason>.check(space.destroy(), subject: "SLSSpaceDestroy") }

    fileprivate mutating func relinquish() { space.id = 0 }

    @discardableResult package func bind(_ windowIDs: some Sequence<CGWindowID>, options: UInt32 = 7) -> Bool {
        let windows = windowIDs.filter { $0 != kCGNullWindowID }
        let backend: SkyLightSpaceBackend = space.bridged ? .fallback : .native
        return !windows.isEmpty && moveSkyLightWindows(connection: space.connection, to: space.id, windows: windows.span, options: options, backend: backend)
            && windows.allSatisfy { id in
                let memberships = copySkyLightWindowSpaces(connection: space.connection, windows: [id].span, options: 0x7, backend: backend) as? [NSNumber]
                return memberships?.contains { $0.uint64Value == space.id } == true
            }
    }

    @MainActor @discardableResult package func bind(_ window: NSWindow, options: UInt32 = 7) -> Bool { bind(CGWindowID(exactly: window.windowNumber).map { [$0] } ?? [], options: options) }
}
