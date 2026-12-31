internal import AccessibilityControl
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

public enum ParkPolicy: Codable, Hashable, Sendable {
    case automatic(level: Int32 = LockScreenSpace.defaultLevel, peek: Double = 1)
    case unmanagedSpace(level: Int32 = LockScreenSpace.defaultLevel)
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

        fileprivate var isOffscreen: Bool {
            switch self {
            case .offscreen: true
            case .space, .displaced: false
            }
        }

        fileprivate var space: ParkingSpace? {
            switch self {
            case .space(let space, _): space
            case .offscreen, .displaced: nil
            }
        }
    }

    struct Identity: Codable, Hashable, Sendable {
        let session: Int32
        let process: ProcessInstance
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
    fileprivate var phase: Phase = .prepared
    fileprivate var removalSubmitted: Bool?

    fileprivate var backend: skylight_space_backend { identity.process.pid == getpid() ? .preferred : .fallback }

    package func matches(_ process: ProcessInstance, connection: Int32) -> Bool { identity.process == process && identity.connection == connection }

    fileprivate func advanced(to phase: Phase, submittingRemoval: Bool? = nil) -> Self {
        var next = self
        (next.phase, next.removalSubmitted) = (phase, submittingRemoval ?? removalSubmitted)
        return next
    }
}

public actor UnmanagedSpaceRegistry {
    private let client: UnmanagedSpaceClient
    private let policy: ParkPolicy
    private var framePolicy: FrameWritePolicy
    private var timeout: Duration
    private let journal: JSONFile<[ParkedWindowEntry]>?
    private let queue = DispatchSerialQueue(label: String(reflecting: UnmanagedSpaceRegistry.self))
    private var space: ParkedWindowEntry.ParkingSpace?
    private var entries: IdentifiedArrayOf<ParkedWindowEntry> = []
    private var journalLoaded = false
    private var pendingDestruction: Set<ParkedWindowEntry.ParkingSpace> = []

    public init(
        connection: ServerConnection, policy: ParkPolicy = .automatic(), framePolicy: FrameWritePolicy = .init(), settlingWithin timeout: Duration = .milliseconds(250), stateDirectory: FilePath? = nil
    ) { self.init(client: .live(connection), policy: policy, framePolicy: framePolicy, settlingWithin: timeout, stateDirectory: stateDirectory) }

    init(
        client: UnmanagedSpaceClient, policy: ParkPolicy = .automatic(), framePolicy: FrameWritePolicy = .init(), settlingWithin timeout: Duration = .milliseconds(250), stateDirectory: FilePath? = nil
    ) {
        (self.client, self.policy, self.framePolicy, self.timeout) = (client, policy, framePolicy, timeout)
        journal = stateDirectory.map { directory in
            JSONFile(
                directory.appending("spaces-journal.json").url, encoder: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes], dateEncodingStrategy: .iso8601),
                decoder: JSONDecoder(dateDecodingStrategy: .iso8601))
        }
    }

    isolated deinit { try? shutdown() }

    public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    public var parked: IdentifiedArrayOf<ParkedWindowEntry> { entries.filter { entry in entry.phase == .parked } }

    package func configure(framePolicy: FrameWritePolicy, settlingWithin timeout: Duration) { (self.framePolicy, self.timeout) = (framePolicy, timeout) }

    // --- [PARKING]

    public func park(windowID: CGWindowID, displayBounds: CGRect, requiringSpace: Bool = false) throws(WindowServerError) -> ParkedWindowEntry {
        try loadPendingJournal()
        let window = try WindowServerError.require(client.window(windowID), or: .absent)
        switch entries[id: windowID] {
        case let prior? where window.identity == prior.identity && (prior.phase == .parking || prior.phase == .parked):
            try confirm(prior, requiringSpace: requiringSpace)
            return try settleParked(prior)
        case let prior:
            let stale = [prior].compactMap(\.self).filter { prior in window.identity != prior.identity || prior.phase != .prepared || !prior.placement.isOffscreen }
            try WindowServerError.require(stale.allSatisfy { prior in client.hasExited(prior.identity) }, .refused)
            try settle(stale, to: nil)
            return try park(windowID, window: window, display: displayBounds, requiringSpace: requiringSpace)
        }
    }

    private func park(_ id: CGWindowID, window: UnmanagedSpaceClient.Window, display: CGRect, requiringSpace: Bool) throws(WindowServerError) -> ParkedWindowEntry {
        switch policy {
        case .unmanagedSpace(let level): return try park(id, window: window, inSpaceAt: level)
        case .offscreenCorner(let peek):
            try WindowServerError.require(!requiringSpace, .refused)
            return try park(id, window: window, beside: display, peek: peek)
        case .automatic(let level, let peek):
            do throws(WindowServerError) { return try park(id, window: window, inSpaceAt: level) } catch where !requiringSpace && error == WindowServerError(CGError.notImplemented) {
                return try park(id, window: window, beside: display, peek: peek)
            }
        }
    }

    private func park(_ id: CGWindowID, window: UnmanagedSpaceClient.Window, inSpaceAt level: Int32) throws(WindowServerError) -> ParkedWindowEntry {
        space = space.flatMap { held in client.spaceExists(held.id, held.backend) == false ? nil : held }
        try WindowServerError.require(space.map(pendingDestruction.contains) != true, .unansweredMayHaveRun)
        try WindowServerError.require(space.map(client.owns) != false, .unanswered)
        let backend = space?.backend ?? .preferred
        let opening = client.membership(id, backend) ?? []
        try WindowServerError.require(window.isSticky == false && opening.count == 1 && ![0, space?.id].contains(opening[0]), .init(CGError.notImplemented))
        try WindowServerError.require(client.isManaged(opening[0]) || client.spaceExists(opening[0], backend) == true, .unanswered)
        let owner =
            switch space {
            case let held?: held
            case nil: try client.create(level, timeout)
            }
        space = owner
        let entry = ParkedWindowEntry(id: id, placement: .space(owner, restore: opening[0]), originalFrame: window.frame, parkedAt: client.now(), identity: window.identity)
        do throws(WindowServerError) { try prepare(entry) } catch {
            let cleanup = WindowServerError.failure { () throws(WindowServerError) in try release([owner]) }
            throw error.adding([cleanup])
        }
        try submit(revertingTo: entry) { () throws(WindowServerError) in try client.change(id, owner.id, .replacing, entry.backend) }
        try confirm(entry, requiringSpace: true)
        return try settleParked(entry)
    }

    private func park(_ id: CGWindowID, window: UnmanagedSpaceClient.Window, beside display: CGRect, peek: Double) throws(WindowServerError) -> ParkedWindowEntry {
        let frame = try WindowServerError.require(client.frame(id, window.identity.process.pid), or: .unanswered)
        try WindowServerError.require(frame.isFiniteNonEmpty, .unanswered)
        let hidden = try offscreen(frame, display: display, peek: peek)
        var entry = ParkedWindowEntry(id: id, placement: .offscreen(frame: hidden), originalFrame: frame, parkedAt: client.now(), identity: window.identity)
        try prepare(entry)
        let written = try write(hidden, revertingTo: entry)
        try WindowServerError.require(framePolicy.matches(written, expected: hidden), .readBack(.rect(written)))
        entry.placement = .offscreen(frame: written)
        return try settleParked(entry)
    }

    private func offscreen(_ frame: CGRect, display: CGRect, peek: Double) throws(WindowServerError) -> CGRect {
        try WindowServerError.require(peek.isFinite && display.isFiniteNonEmpty, .invalidValue(.rect(display)))
        let (inset, others) = (max(0, peek), try client.displays().filter { bounds in bounds != display })
        let corner = CGRect(origin: CGPoint(x: display.maxX - inset, y: display.maxY - inset), size: frame.size)
        let centered = CGRect(origin: CGPoint(x: display.midX - frame.width / 2, y: display.midY - frame.height / 2), size: frame.size)
        let hidden = others.contains { $0.intersects(corner) } ? centered.moved(beyond: .right, of: display, peek: inset, avoiding: others) : corner
        try WindowServerError.require(others.allSatisfy { !$0.intersection(hidden).isFiniteNonEmpty }, .refused)
        return hidden
    }

    private func prepare(_ entry: ParkedWindowEntry) throws(WindowServerError) {
        try store(entry)
        try requireIdentity(of: entry)
        try WindowServerError.require(entry.placement.space.map(client.owns) != false, .unanswered)
        try record(.parking, for: entry)
    }

    private func confirm(_ entry: ParkedWindowEntry, requiringSpace: Bool) throws(WindowServerError) {
        switch entry.placement {
        case .space(let space, let restore): try requireMembership(of: entry.id, to: space.id, excluding: restore, backend: space.backend)
        case .offscreen(let hidden), .displaced(let hidden):
            try WindowServerError.require(!requiringSpace, .refused)
            let observed = try client.frame(entry.id, entry.identity.process.pid)
            try WindowServerError.require(observed.map { framePolicy.matches($0, expected: hidden) } == true, .readBack(observed.map(AttributeScalar.rect)))
        }
    }

    private func settleParked(_ entry: ParkedWindowEntry) throws(WindowServerError) -> ParkedWindowEntry {
        try requireIdentity(of: entry)
        let parked = entry.advanced(to: .parked)
        try store(parked)
        return parked
    }

    // --- [RECOVERY]

    public func retainRestoration(windowID: CGWindowID, process: ProcessInstance, originalFrame: CGRect, expectedFrame: CGRect) throws(WindowServerError) {
        try WindowServerError.require(originalFrame.isFiniteNonEmpty, .invalidValue(.rect(originalFrame)))
        let session = try client.session()
        switch try client.window(windowID) {
        case nil: ()
        case let window?:
            let identity = window.identity
            try WindowServerError.require(identity.session == session && identity.process == process && identity.connection > 0, .refused)
            try loadPendingJournal()
            switch (entries[id: windowID], entries[id: windowID]?.placement) {
            case (let prior?, .displaced?) where prior.identity == identity && prior.originalFrame == originalFrame: ()
            case (.some, _): throw .refused
            case (nil, _) where framePolicy.matches(window.frame, expected: originalFrame): ()
            case (nil, _):
                try WindowServerError.require(window.frame.isFiniteNonEmpty, .unanswered)
                try WindowServerError.require(framePolicy.matches(window.frame, expected: expectedFrame), .readBack(.rect(window.frame)))
                try store(.init(id: windowID, placement: .displaced(frame: window.frame), originalFrame: originalFrame, parkedAt: client.now(), identity: identity))
            }
        }
    }

    public func unpark(windowID: CGWindowID, targetSpaceID: SpaceRecord.ID? = nil) throws(WindowServerError) -> ParkedWindowEntry? {
        try loadPendingJournal()
        return try settle([entries[id: windowID]].compactMap(\.self), to: targetSpaceID).first
    }

    public func recoverPendingJournal() throws(WindowServerError) -> [ParkedWindowEntry] {
        try loadPendingJournal(reloading: true)
        return try settle(entries.elements, to: nil)
    }

    public func shutdown() throws(WindowServerError) { try settle(entries.elements, to: nil) }

    @discardableResult public func reconcileSpaces() throws(WindowServerError) -> [ParkedWindowEntry] {
        let (released, cleanup) = try reconcileParking()
        try cleanup?.raise()
        return released
    }

    package func reconcileParking() throws(WindowServerError) -> (released: [ParkedWindowEntry], cleanup: WindowServerError?) {
        let missing = Set(entries.compactMap(\.placement.space)).filter { parking in client.spaceExists(parking.id, parking.backend) == false }
        let session = try missing.isEmpty ? nil : client.session()
        let released = try entries.elements.filter { entry throws(WindowServerError) in
            switch entry.placement.space {
            case let parking? where missing.contains(parking) && !isForeign(entry, to: session):
                let isPresent = try client.window(entry.id)?.identity == entry.identity
                return !isPresent || client.membership(entry.id, parking.backend)?.contains { id in id != 0 && id != parking.id } == true
            case .some, nil: return false
            }
        }
        let unflushed = WindowServerError.failure { () throws(WindowServerError) in try update { journal in released.forEach { entry in journal[id: entry.id] = nil } } }
        try (released.allSatisfy { entries[id: $0.id] == nil } ? nil : unflushed)?.raise()
        let unreleased = WindowServerError.failure { () throws(WindowServerError) in try release(missing) }
        return (released, WindowServerError([unflushed, unreleased]))
    }

    @discardableResult private func settle(_ pending: [ParkedWindowEntry], to destination: SpaceRecord.ID?) throws(WindowServerError) -> [ParkedWindowEntry] {
        let session = try pending.isEmpty ? nil : client.session()
        do throws(WindowServerError) {
            return try WindowServerError.withCleanup { () throws(WindowServerError) in
                try pending.mapCollectingErrors { entry throws(WindowServerError) in try settle(entry, to: destination, in: session) }.compactMap(\.self)
            } cleanup: { () throws(WindowServerError) in
                try release(Set(pending.compactMap(\.placement.space)))
            }
        } catch { throw .recoveryPending(error.errors) }
    }

    private func settle(_ entry: ParkedWindowEntry, to destination: SpaceRecord.ID?, in session: Int32?) throws(WindowServerError) -> ParkedWindowEntry? {
        try WindowServerError.require(!isForeign(entry, to: session), .refused)
        switch entry.phase {
        case _ where entry.identity.session != session && entry.placement.space.map(client.owns) != true:
            try update { entries in entries[id: entry.id] = nil }
            return nil
        case .cleanupPending: return nil
        case .prepared, .parking, .parked, .restoring:
            let restored = try restore(entry, to: destination)
            let isLast = entry.placement.space.map { space in !entries.contains { $0.id != entry.id && $0.identity.session == session && $0.placement.space == space && $0.phase != .cleanupPending } }
            try update { entries in entries[id: entry.id] = isLast == true ? entry.advanced(to: .cleanupPending) : nil }
            return restored
        }
    }

    private func restore(_ entry: ParkedWindowEntry, to destination: SpaceRecord.ID?) throws(WindowServerError) -> ParkedWindowEntry? {
        let window = try client.window(entry.id)
        switch (entry.placement, entry.phase) {
        case _ where window?.identity != entry.identity: return nil
        case (.displaced(let source), _): try restoreFrame(of: entry, from: source, observed: window?.frame)
        case (.offscreen, .prepared): return entry
        case (.offscreen(let hidden), _): try restoreFrame(of: entry, from: hidden, observed: client.frame(entry.id, entry.identity.process.pid))
        case (.space(let space, _), .restoring(let requested)): try requireMembership(of: entry.id, to: requested, excluding: space.id, backend: space.backend)
        case (.space(let space, let original), _): try withdraw(entry, from: space, original: original, to: destination ?? original)
        }
        try requireIdentity(of: entry)
        return entry
    }

    private func restoreFrame(of entry: ParkedWindowEntry, from source: CGRect, observed: CGRect?) throws(WindowServerError) {
        let original = entry.originalFrame
        switch (entry.phase, observed) {
        case (let phase, let frame?) where framePolicy.matches(frame, expected: original): try WindowServerError.require(phase != .parking, .unansweredMayHaveRun)
        case (.restoring, _): throw .unansweredMayHaveRun
        case (_, let frame?) where framePolicy.matches(frame, expected: source):
            try requireIdentity(of: entry)
            try record(.restoring(space: nil), for: entry)
            let written = try write(original, revertingTo: entry)
            try WindowServerError.require(written.isFiniteNonEmpty, .unansweredMayHaveRun)
            try WindowServerError.require(framePolicy.matches(written, expected: original), .readBack(.rect(written)))
        case (.prepared, let frame?) where frame.isFiniteNonEmpty: throw .readBack(.rect(frame))
        case (.prepared, _): throw .unanswered
        default: throw .unansweredMayHaveRun
        }
    }

    private func withdraw(_ entry: ParkedWindowEntry, from space: ParkedWindowEntry.ParkingSpace, original: SpaceRecord.ID?, to target: SpaceRecord.ID?) throws(WindowServerError) {
        switch entry.phase {
        case .parking: try requireMembership(of: entry.id, to: space.id, excluding: original, backend: space.backend)
        default: ()
        }
        try WindowServerError.require(target != space.id && target != 0, .refused)
        let present = try WindowServerError.require(client.membership(entry.id, space.backend), or: .unanswered)
        switch present.firstIndex(of: space.id) {
        case nil: try WindowServerError.require(target.map { Set(present) == [$0] } ?? !present.isEmpty, .unansweredMayHaveRun)
        case .some:
            try WindowServerError.require(client.owns(space), .refused)
            try WindowServerError.require(target == nil ? present.count > 1 : present.count == 1, .unanswered)
            let change: skylight_space_membership = try target.map { id throws(WindowServerError) in try client.isManaged(id) ? .moving : .replacing } ?? .removing
            try requireIdentity(of: entry)
            try record(.restoring(space: target), for: entry)
            try submit(revertingTo: entry) { () throws(WindowServerError) in try client.change(entry.id, target ?? space.id, change, entry.backend) }
            try requireMembership(of: entry.id, to: target, excluding: space.id, backend: space.backend)
        }
    }

    // --- [REMOVAL]

    private func release(_ candidates: Set<ParkedWindowEntry.ParkingSpace>) throws(WindowServerError) {
        let session = try entries.contains { $0.placement.space != nil } ? client.session() : nil
        let unused = candidates.union([space].compactMap(\.self)).filter { parking in
            entries.allSatisfy { entry in entry.placement.space != parking || (entry.phase == .cleanupPending && !isForeign(entry, to: session)) }
        }
        _ = try unused.sorted { lhs, rhs in lhs.id < rhs.id }.mapCollectingErrors { parking throws(WindowServerError) in try destroy(parking) }
    }

    private func destroy(_ parking: ParkedWindowEntry.ParkingSpace) throws(WindowServerError) {
        let cleanup = entries.first { $0.placement.space == parking }
        let isPresent = client.spaceExists(parking.id, parking.backend)
        let isSubmitted = pendingDestruction.contains(parking) || cleanup?.removalSubmitted == true
        switch isPresent {
        case _ where isPresent == false: break
        case _ where isSubmitted: try requireAbsence(of: parking)
        default:
            try WindowServerError.require(isPresent == true && client.owns(parking), .unanswered)
            try record(.cleanupPending, for: cleanup, submittingRemoval: true)
            try submit(revertingTo: cleanup) { () throws(WindowServerError) in try client.destroy(parking) }
            pendingDestruction.insert(parking)
            try requireAbsence(of: parking)
        }
        try update { entries in entries.removeAll { entry in entry.placement.space == parking } }
        pendingDestruction.remove(parking)
        space = space == parking ? nil : space
    }

    private func requireAbsence(of parking: ParkedWindowEntry.ParkingSpace) throws(WindowServerError) {
        try ContinuousClock().wait(within: timeout) { client.spaceExists(parking.id, parking.backend) == false }
    }

    // --- [SETTLEMENT]

    private func write(_ frame: CGRect, revertingTo prior: ParkedWindowEntry) throws(WindowServerError) -> CGRect {
        do throws(WindowServerError) { return try client.write(prior.id, prior.identity.process.pid, frame, framePolicy) } catch {
            let mayHaveMoved = error.errors.contains { failure in
                switch failure.cause {
                case .unanswered, .unansweredMayHaveRun, .readBack, .recoveryPending: true
                default: false
                }
            }
            throw mayHaveMoved ? error : reverting(to: prior, after: error)
        }
    }

    private func submit(revertingTo prior: ParkedWindowEntry?, _ operation: () throws(WindowServerError) -> Void) throws(WindowServerError) {
        let refusal = WindowServerError.failure(of: operation).flatMap { failure in failure.cause == .unansweredMayHaveRun ? nil : failure }
        try refusal.map { failure in reverting(to: prior, after: failure) }?.raise()
    }

    private func reverting(to prior: ParkedWindowEntry?, after failure: WindowServerError) -> WindowServerError {
        failure.adding([WindowServerError.failure { () throws(WindowServerError) in try store(prior) }])
    }

    private func isForeign(_ entry: ParkedWindowEntry, to session: Int32?) -> Bool { entry.identity.session != session && !client.hasExited(entry.identity) }
    private func requireIdentity(of entry: ParkedWindowEntry) throws(WindowServerError) { try WindowServerError.require(client.window(entry.id)?.identity == entry.identity, .absent) }

    private func requireMembership(of id: CGWindowID, to destination: SpaceRecord.ID?, excluding source: SpaceRecord.ID?, backend: skylight_space_backend) throws(WindowServerError) {
        try ContinuousClock().wait(within: timeout) {
            let present = Set(client.membership(id, backend) ?? [])
            return !present.isEmpty && destination.map { present == [$0] } != false && source.map(present.contains) != true
        }
    }

    // --- [JOURNAL]

    private func loadPendingJournal(reloading: Bool = false) throws(WindowServerError) {
        switch journal {
        case let journal? where reloading || !journalLoaded:
            do throws(FileError) {
                entries = try IdentifiedArray(entries.elements + (journal.read() ?? [])) { existing, _ in existing }
                journalLoaded = true
            } catch .decoding(let cause, _) {
                _ = try WindowServerError.catching { try journal.remove() }
                journalLoaded = true
                throw .recoveryPending([WindowServerError(classifying: cause)])
            } catch { throw WindowServerError(classifying: error) }
        case .some, nil: ()
        }
    }

    private func record(_ phase: ParkedWindowEntry.Phase, for prior: ParkedWindowEntry?, submittingRemoval: Bool? = nil) throws(WindowServerError) {
        do throws(WindowServerError) { try store(prior?.advanced(to: phase, submittingRemoval: submittingRemoval)) } catch { throw reverting(to: prior, after: error) }
    }

    private func store(_ entry: ParkedWindowEntry?) throws(WindowServerError) {
        switch entry {
        case let entry?: try update { $0[id: entry.id] = entry }
        case nil: ()
        }
    }

    private func update(_ change: (inout IdentifiedArrayOf<ParkedWindowEntry>) -> Void) throws(WindowServerError) {
        var updated = entries
        change(&updated)
        let failure = updated == entries ? nil : FileError.failure { () throws(FileError) in try journal?.write(updated.elements) }
        let isCommitted =
            switch failure {
            case nil, .replacementCommitted?: true
            case .some: false
            }
        entries = isCommitted ? updated : entries
        try failure.map(WindowServerError.init(classifying:))?.raise()
    }
}

struct UnmanagedSpaceClient: Sendable {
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
    var create: @Sendable (Int32, Duration) throws(WindowServerError) -> ParkedWindowEntry.ParkingSpace
    var destroy: @Sendable (ParkedWindowEntry.ParkingSpace) throws(WindowServerError) -> Void
    var change: @Sendable (CGWindowID, SpaceRecord.ID, skylight_space_membership, skylight_space_backend) throws(WindowServerError) -> Void
    var frame: @Sendable (CGWindowID, pid_t) throws(WindowServerError) -> CGRect?
    var write: @Sendable (CGWindowID, pid_t, CGRect, FrameWritePolicy) throws(WindowServerError) -> CGRect
    var displays: @Sendable () throws(WindowServerError) -> [CGRect] = { [] }
    var now: @Sendable () -> Date = Date.init
    var isManaged: @Sendable (SpaceRecord.ID) throws(WindowServerError) -> Bool = { _ throws(WindowServerError) in false }

    static func live(_ connection: ServerConnection) -> Self {
        let session = Result { () throws(WindowServerError) -> Int32 in try WindowServerError.catching { try audit_token_to_asid(ProcessInstance.current().auditToken()) } }
        let (transport, shared) = (connection.transport, connection.sharedConnectionID)
        @Sendable func submit(_ operation: () -> CGError) throws(WindowServerError) {
            try connection.requireOpen()
            try WindowServerError.checkSubmission(operation())
        }
        return Self(
            session: { () throws(WindowServerError) in try session.get() }, hasExited: { identity in identity.process.hasExited },
            window: { windowID throws(WindowServerError) in
                try connection.window(id: windowID, reading: []).map { record throws(WindowServerError) -> Window in
                    try WindowServerError.require(record.ownerConnection > 0 && record.ownerPID > 0, .unanswered)
                    let identity = try ParkedWindowEntry.Identity(session: session.get(), process: transport.processInstance(record.ownerPID), connection: record.ownerConnection)
                    return Window(identity: identity, frame: record.bounds, isSticky: record.isSticky)
                }
            }, membership: { windowID, backend in SpaceRecord.membership(of: windowID, on: shared, backend: backend) },
            spaceExists: { id, backend in SpaceRecord.presence(of: id, on: shared, backend: backend) },
            owns: { space in copySkyLightSpaceName(connection: shared, space: space.id.rawValue, backend: space.backend) as String? == space.token.uuidString },
            create: { level, timeout throws(WindowServerError) in
                try connection.requireOpen()
                let token = UUID()
                let created = try OwnedSpace(on: shared, kind: .unmanaged(level: level), recoveryName: token.uuidString)
                let creation = created.creation
                try ContinuousClock().wait(within: timeout, until: creation.isConfirmed)
                return ParkedWindowEntry.ParkingSpace(id: created.persist().id, token: token, bridged: creation.backend == .fallback)
            },
            destroy: { space throws(WindowServerError) in
                try submit { removeSkyLightSpace(connection: shared, space: space.id.rawValue, backend: space.backend, recoveryName: space.token.uuidString as CFString) }
            }, change: { windowID, spaceID, membership, backend throws(WindowServerError) in try submit { transport.changeMembership(shared, [windowID], [spaceID], membership, backend) } },
            frame: connection.windowAccess.frame, write: { windowID, pid, frame, policy throws(WindowServerError) in try connection.frameWriter.write(frame, to: windowID, pid: pid, policy: policy) },
            displays: { () throws(WindowServerError) in try WindowServerError.catching { try Display.ids().map(\.bounds) } },
            isManaged: { id throws(WindowServerError) in
                let kind = try connection.withQueryConnection { query throws(WindowServerError) in try transport.spacesForChange([id], on: query)[id]?.kind }
                switch kind {
                case .unmanaged?: return false
                case .desktop?, .fullscreen?: return true
                case nil: throw .unanswered
                case .system?, .tiled?, .unknown?: throw .refused
                }
            })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContinuousClock {
    fileprivate func wait(within timeout: Duration, until isObserved: () -> Bool) throws(WindowServerError) {
        let deadline = now.advanced(by: timeout)
        let remaining = sequence(first: timeout) { _ in now.duration(to: deadline) }.lazy.prefix { time in time > .zero && !Task.isCancelled }
        let wasObserved =
            isObserved()
            || remaining.contains { time in
                Thread.sleep(forTimeInterval: min(.milliseconds(16), time) / .seconds(1))
                return isObserved()
            }
        try WindowServerError.require(wasObserved, .unansweredMayHaveRun)
    }
}
