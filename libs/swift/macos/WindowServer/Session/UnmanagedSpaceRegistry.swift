package import AppKit
internal import CasePathsCore
package import CoreGraphics
internal import Darwin
internal import Desktop
internal import Encoding
internal import Files
package import Foundation
package import IdentifiedCollections
internal import MacOSSPI
package import Processes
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

    struct ParkingSpace: Codable, Hashable, Sendable {
        let id: UInt64
        let token: UUID
        let bridged: Bool

        var backend: SkyLightSpaceBackend { bridged ? .fallback : .native }
    }

    fileprivate enum Phase: Codable, Hashable, Sendable {
        case prepared
        case parked
        case restoring(space: UInt64?)
        case restoringFrame
        case cleanupPending
    }

    package let id: CGWindowID
    package fileprivate(set) var placement: Placement
    package let originalFrame: CGRect
    package let parkedAt: Date
    fileprivate let identity: Identity?
    fileprivate let parkingSpace: ParkingSpace?
    fileprivate var phase: Phase

    private enum CodingKeys: String, CodingKey {
        case id
        case placement
        case originalFrame
        case parkedAt
        case identity
        case parkingSpace
        case phase
    }

    private enum LegacyKey: String, CodingKey {
        case windowID
        case parkSpaceID
        case restoreSpaceID
        case parkedFrame
    }

    fileprivate init(id: CGWindowID, placement: Placement, originalFrame: CGRect, parkedAt: Date, identity: Identity?, parkingSpace: ParkingSpace?, phase: Phase = .prepared) {
        (self.id, self.placement, self.originalFrame, self.parkedAt, self.identity, self.parkingSpace, self.phase) = (id, placement, originalFrame, parkedAt, identity, parkingSpace, phase)
    }

    package init(from decoder: any Decoder) throws(DecodingError) {
        let (row, legacy) = try DecodingError.converting(at: decoder.codingPath) { try (decoder.container(keyedBy: CodingKeys.self), decoder.container(keyedBy: LegacyKey.self)) }
        let id = try DecodingError.converting(at: decoder.codingPath) { try row.decodeField(forKey: .id, as: CGWindowID?.self) ?? legacy.decodeField(forKey: .windowID, as: CGWindowID.self) }
        let placement: Placement =
            switch try (row.decodeField(forKey: .placement, as: Placement?.self), legacy.decodeField(forKey: .parkSpaceID, as: UInt64?.self)) {
            case (let current?, _): current
            case (nil, let space?): try .space(id: space, restore: legacy.decodeField(forKey: .restoreSpaceID))
            case (nil, nil): try .offscreen(frame: legacy.decodeField(forKey: .parkedFrame))
            }
        self.init(
            id: id, placement: placement, originalFrame: try row.decodeField(forKey: .originalFrame), parkedAt: try row.decodeField(forKey: .parkedAt),
            identity: try row.decodeField(forKey: .identity), parkingSpace: try row.decodeField(forKey: .parkingSpace),
            phase: try row.decodeField(forKey: .phase, as: Phase?.self) ?? .prepared)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct UnmanagedSpaceClient: Sendable {
    struct Window: Sendable {
        let identity: ParkedWindowEntry.Identity
        let frame: CGRect
    }

    var session: @Sendable () throws(WindowServerError) -> Int32
    var window: @Sendable (CGWindowID) throws(WindowServerError) -> Window?
    var membership: @Sendable (CGWindowID, SkyLightSpaceBackend) -> [UInt64]?
    var spaceExists: @Sendable (UInt64, SkyLightSpaceBackend) -> Bool?
    var owns: @Sendable (ParkedWindowEntry.ParkingSpace) -> Bool
    var create: @Sendable (Int32) throws(WindowServerError) -> ParkedWindowEntry.ParkingSpace
    var destroy: @Sendable (ParkedWindowEntry.ParkingSpace) throws(WindowServerError) -> Void
    var move: @Sendable (CGWindowID, UInt64, SkyLightSpaceBackend) throws(WindowServerError) -> Void
    var remove: @Sendable (CGWindowID, UInt64, SkyLightSpaceBackend) throws(WindowServerError) -> Void
    var frame: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> CGRect?
    var write: @Sendable (CGWindowID, pid_t, CGRect) throws(WindowServerError) -> CGRect
    var displays: @Sendable () throws(WindowServerError) -> [CGRect] = { [] }
    var now: @Sendable () -> Date = Date.init

    fileprivate static let frameWritePolicy = FrameWritePolicy(verifyReadBack: true)

    package static func live(_ connection: ServerConnection, accessor: AXWindowAccess) -> Self {
        let writer = FrameWriter(accessor: accessor, policy: frameWritePolicy)
        let session = Result { () throws(WindowServerError) -> Int32 in
            try WindowServerError.catching { try audit_token_to_asid(ProcessInstance.current().auditToken()) }
        }
        return Self(
            session: { () throws(WindowServerError) in try session.get() },
            window: { windowID throws(WindowServerError) in
                let record = connection.window(id: windowID, reading: [])
                return switch (record, record?.ownerConnection) {
                case (let record?, let owner?) where owner > 0 && record.ownerPID > 0:
                    try WindowServerError.catching {
                        let process = try ProcessInstance(of: record.ownerPID)
                        return Window(identity: .init(session: try session.get(), pid: process.pid, processStart: process.started, connection: owner), frame: record.bounds)
                    }
                case (nil, _) where SkyLightRegistry.publicWindows([windowID])?.isEmpty == true: nil
                default: throw WindowServerError(.unanswered)
                }
            },
            membership: { windowID, backend in
                (copySkyLightWindowSpaces(connection: connection.sharedConnectionID, windows: [windowID].span, options: 0x7, backend: backend) as? [NSNumber])?.map(\.uint64Value)
            },
            spaceExists: { spaceID, backend in
                var exists = false
                return unsafe skyLightSpaceExists(on: connection.sharedConnectionID, space: spaceID, backend: backend, exists: &exists) == .success ? exists : nil
            }, owns: { space in copySkyLightSpaceName(connection: connection.sharedConnectionID, space: space.id, backend: space.backend) as String? == space.token.uuidString },
            create: { level throws(WindowServerError) in
                let token = UUID()
                var created = try SkyLightUnmanagedSpace.acquire(on: connection.sharedConnectionID, level: level, recoveryName: token.uuidString as CFString)
                let space = ParkedWindowEntry.ParkingSpace(id: created.id, token: token, bridged: created.bridged)
                created.id = 0
                return space
            },
            destroy: { space throws(WindowServerError) in
                try WindowServerError.check(
                    destroySkyLightParkingSpace(connection: connection.sharedConnectionID, space: space.id, backend: space.backend, recoveryName: space.token.uuidString as CFString))
            },
            move: { windowID, spaceID, backend throws(WindowServerError) in
                try WindowServerError.check(
                    moveSkyLightWindows(connection: connection.sharedConnectionID, to: spaceID, windows: [windowID].span, options: 0x7, backend: backend) ? .success : .cannotComplete)
            },
            remove: { windowID, spaceID, backend throws(WindowServerError) in
                try WindowServerError.check(
                    removeSkyLightWindows(connection: connection.sharedConnectionID, windows: [windowID].span, from: [spaceID].span, backend: backend) ? .success : .cannotComplete)
            }, frame: accessor.frame, write: { windowID, pid, frame throws(WindowServerError) in try writer.write(frame, to: windowID, pid: pid) },
            displays: { () throws(WindowServerError) in try WindowServerError.catching { try Display.ids().map(CGDisplayBounds) } })
    }
}

package final class UnmanagedSpaceRegistry: Sendable {
    // --- [STATE]

    private enum SpaceLease {
        case owned(ParkedWindowEntry.ParkingSpace)
        case retiring(ParkedWindowEntry.ParkingSpace)
    }

    private struct State {
        var space: SpaceLease?
        var entries: IdentifiedArrayOf<ParkedWindowEntry> = []
        var journalLoaded = false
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
        switch Result(catching: { () throws(WindowServerError) in try shutdown() }) {
        case .success, .failure: ()
        }
    }

    // --- [PARKING]

    package func park(windowID: CGWindowID, displayBounds: CGRect, requiringSpace: Bool = false) throws(WindowServerError) -> ParkedWindowEntry {
        try state.withLock { current throws(WindowServerError) -> ParkedWindowEntry in
            try loadPendingJournal(in: &current)
            switch current.space {
            case .retiring?: try release(in: &current, affected: [])
            case .owned?, nil: ()
            }
            let window = try client.window(windowID)
            switch (window, current.entries[id: windowID]) {
            case (nil, _): throw WindowServerError(.absent)
            case (let window?, let prior?) where window.identity == prior.identity && prior.phase == .parked:
                switch prior.placement {
                case .offscreen where requiringSpace: throw .init(.refused)
                default: try confirmParking(prior, pid: window.identity.pid)
                }
                return prior
            case (.some, .some): throw WindowServerError(.refused)
            case (let window?, nil): return try park(windowID, window: window, display: displayBounds, requiringSpace: requiringSpace, in: &current)
            }
        }
    }

    private func park(_ id: CGWindowID, window: UnmanagedSpaceClient.Window, display: CGRect, requiringSpace: Bool, in state: inout State) throws(WindowServerError) -> ParkedWindowEntry {
        func offscreenPlan(_ peek: Double) throws(WindowServerError) -> (ParkedWindowEntry.Placement, ParkedWindowEntry.ParkingSpace?, CGRect) {
            let frame =
                switch try client.frame(id, window.identity.pid) {
                case let observed? where observed.isFiniteNonEmpty: observed
                default: throw .init(.unanswered)
                }
            return (try offscreen(frame, display: display, peek: peek), nil, frame)
        }
        let plan: (placement: ParkedWindowEntry.Placement, space: ParkedWindowEntry.ParkingSpace?, original: CGRect) =
            switch policy {
            case .offscreenCorner where requiringSpace: throw .init(.refused)
            case .offscreenCorner(let peek): try offscreenPlan(peek)
            case .unmanagedSpace(let level): try nativePlacement(of: id, frame: window.frame, level: level, in: &state)
            case .automatic(let level, let peek):
                switch Result(catching: { () throws(WindowServerError) in try nativePlacement(of: id, frame: window.frame, level: level, in: &state) }) {
                case .success(let native): native
                case .failure(let error) where !requiringSpace && error.reason.is(\.windowServer): try offscreenPlan(peek)
                case .failure(let error): throw error
                }
            }
        var entry = ParkedWindowEntry(id: id, placement: plan.placement, originalFrame: plan.original, parkedAt: client.now(), identity: window.identity, parkingSpace: plan.space)
        try store(entry, in: &state)
        try requireIdentity(of: entry)
        switch (plan.placement, plan.space) {
        case (.space(let space, let restore), let owner?) where client.owns(owner):
            try client.move(id, space, owner.backend)
            try requireMembership(of: id, to: space, excluding: restore, backend: owner.backend)
        case (.offscreen(let hidden), _): entry.placement = try .offscreen(frame: client.write(id, window.identity.pid, hidden))
        case (.space, _): throw .init(.unanswered)
        }
        try requireIdentity(of: entry)
        entry.phase = .parked
        try store(entry, in: &state)
        return entry
    }

    private func nativePlacement(of id: CGWindowID, frame: CGRect, level: Int32, in state: inout State) throws(WindowServerError) -> (ParkedWindowEntry.Placement, ParkedWindowEntry.ParkingSpace, CGRect) {
        let owner =
            switch state.space {
            case .owned(let owned)?: owned
            case .retiring?: throw WindowServerError(.refused)
            case nil: try client.create(level)
            }
        state.space = .owned(owner)
        return switch client.membership(id, owner.backend) {
        case let spaces? where spaces.count == 1 && spaces[0] != 0 && spaces[0] != owner.id && client.owns(owner): (.space(id: owner.id, restore: spaces[0]), owner, frame)
        default: throw .init(CGError.notImplemented)
        }
    }

    private func offscreen(_ frame: CGRect, display: CGRect, peek: Double) throws(WindowServerError) -> ParkedWindowEntry.Placement {
        let inset = try
            (frame.isFiniteNonEmpty && display.isFiniteNonEmpty && peek.isFinite
            ? .success(max(0, peek)) : Result<Double, WindowServerError>.failure(.init(.invalidValue(.rect(frame))))).get()
        let others = try client.displays().filter { bounds in bounds != display }
        let corner = CGRect(origin: CGPoint(x: display.maxX - inset, y: display.maxY - inset), size: frame.size)
        let centered = CGRect(origin: CGPoint(x: display.midX - frame.width / 2, y: display.midY - frame.height / 2), size: frame.size)
        let hidden = others.contains { $0.intersects(corner) } ? centered.parked(beyond: .right, of: display, peek: inset, avoiding: others) : corner
        return switch others.first(where: { $0.intersection(hidden).isFiniteNonEmpty }) {
        case .some: throw .init(.refused)
        case nil: .offscreen(frame: hidden)
        }
    }

    // --- [RECOVERY]

    package func retainRestoration(windowID: CGWindowID, process: ProcessInstance, originalFrame: CGRect, expectedFrame: CGRect) throws(WindowServerError) {
        try state.withLock { current throws(WindowServerError) in
            switch originalFrame.isFiniteNonEmpty ? nil : originalFrame {
            case let invalid?: throw .init(.invalidValue(.rect(invalid)))
            case nil: ()
            }
            let session = try client.session()
            let window: UnmanagedSpaceClient.Window
            switch try client.window(windowID) {
            case nil: return
            case let live? where live.identity.session == session && live.identity.pid == process.pid && live.identity.processStart == process.started && live.identity.connection > 0: window = live
            case .some: throw .init(.refused)
            }
            let identity = window.identity
            try loadPendingJournal(in: &current)
            switch current.entries[id: windowID] {
            case let prior? where prior.phase == .restoringFrame && prior.identity == identity && prior.originalFrame == originalFrame: return
            case .some: throw .init(.refused)
            case nil where Self.matchesFrame(window.frame, originalFrame): return
            case nil where Self.matchesFrame(window.frame, expectedFrame):
                try store(
                    .init(
                        id: windowID, placement: .offscreen(frame: window.frame), originalFrame: originalFrame, parkedAt: client.now(), identity: identity, parkingSpace: nil, phase: .restoringFrame),
                    in: &current)
            case nil where !window.frame.isFiniteNonEmpty: throw .init(.unanswered)
            case nil: throw .init(.readBack(.rect(window.frame)))
            }
        }
    }

    package func unpark(windowID: CGWindowID, targetSpaceID: UInt64? = nil) throws(WindowServerError) -> ParkedWindowEntry? {
        try state.withLock { current throws(WindowServerError) in try settle(current.entries[id: windowID].map { [$0] } ?? [], to: targetSpaceID, in: &current, includingOrphans: false).first }
    }

    package func recoverPendingJournal() throws(WindowServerError) -> [ParkedWindowEntry] {
        try state.withLock { current throws(WindowServerError) in
            try loadPendingJournal(in: &current, reloading: true)
            return try settle(current.entries.elements, to: nil, in: &current)
        }
    }

    package func shutdown() throws(WindowServerError) { try state.withLock { current throws(WindowServerError) in _ = try settle(current.entries.elements, to: nil, in: &current) } }

    private func settle(_ pending: [ParkedWindowEntry], to destination: UInt64?, in state: inout State, includingOrphans: Bool = true) throws(WindowServerError) -> [ParkedWindowEntry] {
        let session = try (pending.isEmpty ? nil : client.session())
        let results = pending.map { entry in
            Result { () throws(WindowServerError) -> ParkedWindowEntry? in
                switch (entry.identity, entry.phase) {
                case (nil, _): throw .init(.unanswered)
                case (let identity?, _) where identity.session != session: throw .init(.refused)
                case (.some, .cleanupPending): return nil
                case (let identity?, _):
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
        let cleanup = Result { () throws(WindowServerError) -> ParkedWindowEntry? in
            try release(in: &state, affected: affected)
            return nil
        }
        let failures = (results + [cleanup]).compactMap { outcome -> WindowServerError? in
            switch outcome {
            case .failure(let error): error
            case .success: nil
            }
        }
        return switch failures {
        case []: results.compactMap { $0[case: \.success].flatMap(\.self) }
        default: throw .init(.attempts(failures))
        }
    }

    private func restore(_ entry: ParkedWindowEntry, identity: ParkedWindowEntry.Identity, to destination: UInt64?, in state: inout State) throws(WindowServerError) -> Bool {
        let window: UnmanagedSpaceClient.Window
        switch try client.window(entry.id) {
        case let live? where live.identity == identity: window = live
        default: return false
        }
        var restoring = entry
        switch (entry.placement, entry.phase) {
        case (.offscreen(let source), .restoringFrame):
            let observed = try window.frame == source ? client.write(entry.id, identity.pid, entry.originalFrame) : window.frame
            switch observed {
            case let frame where Self.matchesFrame(frame, entry.originalFrame): ()
            case let displaced where displaced.isFiniteNonEmpty: throw .init(.readBack(.rect(displaced)))
            default: throw .init(.unanswered)
            }
        case (.space(let space, let original), _):
            let backend = entry.parkingSpace?.backend ?? .preferred
            let target =
                switch entry.phase {
                case .restoring(let requested): requested
                case .restoringFrame: throw .init(.refused)
                case .prepared, .parked, .cleanupPending: destination ?? original
                }
            switch (target, client.membership(entry.id, backend)) {
            case (space, _): throw .init(.refused)
            case (_, nil): throw .init(.unanswered)
            case (_, let membership?) where membership.contains(space):
                switch (entry.parkingSpace, target) {
                case (let owner?, _) where owner.id != space || !client.owns(owner): throw .init(.refused)
                case (nil, _), (.some, _): ()
                }
                switch target {
                case let id? where client.spaceExists(id, backend) == true: ()
                case nil where membership.contains(where: { $0 != space && $0 != 0 }): ()
                default: throw .init(.unanswered)
                }
                restoring.phase = .restoring(space: target)
                try store(restoring, in: &state)
                try requireIdentity(of: entry)
                switch target {
                case let target?: try client.move(entry.id, target, backend)
                case nil: try client.remove(entry.id, space, backend)
                }
                try requireMembership(of: entry.id, to: target, excluding: space, backend: backend)
            case (_, let membership?)
            where (target.map { Set(membership) == [$0] } ?? membership.contains(where: { $0 != 0 })) && (entry.phase != .prepared || client.spaceExists(space, backend) == false): ()
            default: throw .init(.unansweredMayHaveRun)
            }
        case (.offscreen(let hidden), _):
            switch try client.frame(entry.id, identity.pid) {
            case hidden:
                restoring.phase = .restoring(space: nil)
                try store(restoring, in: &state)
                try requireIdentity(of: entry)
                _ = try client.write(entry.id, identity.pid, entry.originalFrame)
            case entry.originalFrame where entry.phase != .prepared: ()
            default: throw .init(.unansweredMayHaveRun)
            }
        }
        try requireIdentity(of: entry)
        return true
    }

    private static func matchesFrame(_ observed: CGRect, _ expected: CGRect) -> Bool {
        let tolerance = UnmanagedSpaceClient.frameWritePolicy.readBackTolerance
        return observed.isFiniteNonEmpty && expected.isFiniteNonEmpty && abs(observed.minX - expected.minX) <= tolerance && abs(observed.minY - expected.minY) <= tolerance
            && abs(observed.width - expected.width) <= tolerance && abs(observed.height - expected.height) <= tolerance
    }

    private func confirmParking(_ entry: ParkedWindowEntry, pid: pid_t) throws(WindowServerError) {
        switch entry.placement {
        case .space(let id, let restore): try requireMembership(of: entry.id, to: id, excluding: restore, backend: entry.parkingSpace?.backend ?? .preferred)
        case .offscreen(let hidden):
            switch try client.frame(entry.id, pid) {
            case hidden: ()
            case let observed: throw .init(.readBack(observed.map(AttributeValue.Scalar.rect)))
            }
        }
    }

    private func requireIdentity(of entry: ParkedWindowEntry) throws(WindowServerError) {
        switch try client.window(entry.id)?.identity {
        case let live? where live == entry.identity: ()
        default: throw .init(.absent)
        }
    }

    private func requireMembership(of id: CGWindowID, to destination: UInt64?, excluding source: UInt64?, backend: SkyLightSpaceBackend) throws(WindowServerError) {
        switch client.membership(id, backend) {
        case let current? where (destination.map { Set(current) == [$0] } ?? current.contains(where: { $0 != 0 })) && (source.map { !current.contains($0) } ?? true): ()
        default: throw .init(.unansweredMayHaveRun)
        }
    }

    private func release(in state: inout State, affected: Set<UInt64>?) throws(WindowServerError) {
        let current: ParkedWindowEntry.ParkingSpace? =
            switch state.space {
            case .owned(let space)?, .retiring(let space)?: space
            case nil: nil
            }
        let grouped = Dictionary(grouping: state.entries.compactMap { entry in entry.placement.parkSpaceID.map { (id: $0, entry: entry) } }, by: \.id).mapValues { $0.map(\.entry) }
        let obsolete = grouped.keys.filter { affected?.contains($0) ?? true }
        let candidates = Set(obsolete).union(current.map { [$0.id] } ?? [])
        let session = grouped.isEmpty ? nil : try client.session()
        let failures = candidates.sorted().compactMap { id -> WindowServerError? in
            let rows = grouped[id] ?? []
            let related = current.flatMap { $0.id == id ? $0 : nil }
            let blocking = rows.first { $0.phase != .cleanupPending || $0.identity?.session != session || $0.identity == nil }
            do throws(WindowServerError) {
                switch blocking {
                case .some: ()
                case nil:
                    let proofs = Set(rows.compactMap(\.parkingSpace)).union(related.map { [$0] } ?? [])
                    switch (proofs.count, proofs.first) {
                    case (1, let proof?) where proof.id == id:
                        state.space = related.map(SpaceLease.retiring) ?? state.space
                        try client.destroy(proof)
                    case (0, _) where client.spaceExists(id, .preferred) == false: ()
                    default: throw .init(.refused)
                    }
                    try update(in: &state) { entries in entries.removeAll { $0.placement.parkSpaceID == id } }
                    state.space = related == nil ? state.space : nil
                }
                return nil
            } catch { return error }
        }
        switch failures {
        case []: ()
        case let errors: throw .init(.attempts(errors))
        }
    }

    // --- [JOURNAL]

    private func loadPendingJournal(in state: inout State, reloading: Bool = false) throws(WindowServerError) {
        switch reloading || !state.journalLoaded ? journal : nil {
        case let journal?:
            let pending = try WindowServerError.catching { try journal.load() }
            state.entries = IdentifiedArray(state.entries.elements + pending) { existing, _ in existing }
            state.journalLoaded = true
        case nil: ()
        }
    }

    private func store(_ entry: ParkedWindowEntry, in state: inout State) throws(WindowServerError) { try update(in: &state) { $0[id: entry.id] = entry } }

    private func update(in state: inout State, _ change: (inout IdentifiedArrayOf<ParkedWindowEntry>) -> Void) throws(WindowServerError) {
        var updated = state.entries
        change(&updated)
        switch updated == state.entries ? nil : journal {
        case let journal?: try WindowServerError.catching { try journal.save(updated.elements) }
        case nil: ()
        }
        state.entries = updated
    }
}

package struct LockScreenSpace: ~Copyable, Sendable {
    private let space: SkyLightUnmanagedSpace

    package var spaceID: UInt64 { space.id }

    package static func isAvailable(connectionID: Int32? = nil) -> Bool {
        switch Result(catching: { () throws(WindowServerError) in try SkyLightRegistry.connectionID(connectionID) }) {
        case .success(let connection): SkyLightUnmanagedSpace.isAvailable(on: connection)
        case .failure: false
        }
    }

    package init(connectionID: Int32? = nil, level: Int32 = 400, options: UInt32 = 1) throws(WindowServerError) {
        space = try SkyLightUnmanagedSpace.acquire(on: SkyLightRegistry.connectionID(connectionID), level: level, options: options)
    }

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SkyLightUnmanagedSpace {
    fileprivate static func acquire(on connection: Int32, level: Int32, options: UInt32 = 1, recoveryName: CFString? = nil) throws(WindowServerError) -> Self {
        var created = Self()
        let status = unsafe Self.create(connection: connection, options: options, level: level, recoveryName: recoveryName, space: &created)
        return switch (status, created.id) {
        case (.success, 1...): created
        case (.success, _): throw WindowServerError(CGError.failure)
        case (let failed, _): throw WindowServerError(failed)
        }
    }
}
