internal import AccessibilityControl
internal import AsyncAlgorithms
internal import Concurrency
public import CoreGraphics
internal import Darwin
public import Desktop
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
public import IdentifiedCollections
internal import MacOSSPI
internal import MemberwiseInit
public import Processes
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum HidingPolicy: Codable, Hashable, Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Offscreen: Hashable, Sendable {
        public var exposure: PaddingInsets = .zero
        public var edges: [Direction] = [.right, .down, .left, .up]

        func frame(for size: CGSize, beside display: CGRect, avoiding others: [CGRect]) throws(WindowServerError) -> CGRect {
            try WindowServerError.require(display.isFiniteNonEmpty && edges.allSatisfy { exposure[$0].isFinite }, .invalidValue(.rect(display)))
            let first = try WindowServerError.require(edges.first, or: .refused)
            let centered = CGRect(x: display.midX - size.width / 2, y: display.midY - size.height / 2, width: size.width, height: size.height)
            let displaced = { (edge: Direction) -> CGRect in centered.placement(beyond: edge, of: display, fallbackEdges: []) { side in max(0, exposure[side]) }.frame }
            let primary = displaced(first)
            let corner = edges.first { $0.axis != first.axis }.map { adjacent -> CGRect in
                var result = primary
                result.origin[keyPath: adjacent.axis.coordinate] = displaced(adjacent).origin[keyPath: adjacent.axis.coordinate]
                return result
            }
            let positions: [CGRect] = [corner].compactMap(\.self) + edges.map(displaced)
            return try WindowServerError.require(positions.first { candidate in others.allSatisfy { !$0.intersection(candidate).isFiniteNonEmpty } }, or: .refused)
        }
    }

    case automatic(level: Int32 = LockScreenSpace.defaultLevel, fallback: Offscreen = .init())
    case unmanagedSpace(level: Int32 = LockScreenSpace.defaultLevel)
    case offscreen(Offscreen)
}

public struct HiddenWindow: Codable, Hashable, Identifiable, Sendable {
    public struct Space: Codable, Hashable, Sendable {
        public let id: SpaceRecord.ID
        let token: UUID
        let bridged: Bool

        var backend: skylight_space_backend { bridged ? .fallback : .native }
    }

    public enum Placement: Codable, Hashable, Sendable {
        case space(Space, restore: SpaceRecord.ID?)
        case offscreen(frame: CGRect)
        case displaced(frame: CGRect)

        fileprivate var space: Space? {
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
        case hiding
        case hidden
        case restoring(space: SpaceRecord.ID?)
        case cleanupPending
    }

    public let id: CGWindowID
    public fileprivate(set) var placement: Placement
    public let originalFrame: CGRect
    public let hiddenAt: Date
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

public final class UnmanagedSpaceRegistry: Sendable {
    private let operations = AsyncLock<Never>()
    private let journal: HiddenWindowJournal

    public convenience init(
        connection: ServerConnection, policy: HidingPolicy = .automatic(), framePolicy: FrameWritePolicy = .init(), settlingWithin timeout: Duration = .milliseconds(250), journalURL: URL? = nil
    ) { self.init(client: .live(connection), policy: policy, framePolicy: framePolicy, settlingWithin: timeout, journalURL: journalURL) }

    init(client: UnmanagedSpaceClient, policy: HidingPolicy = .automatic(), framePolicy: FrameWritePolicy = .init(), settlingWithin timeout: Duration = .milliseconds(250), journalURL: URL? = nil) {
        journal = HiddenWindowJournal(client: client, policy: policy, framePolicy: framePolicy, settlingWithin: timeout, journalURL: journalURL)
    }

    deinit { Task { [journal] in try? await journal.shutdown() } }

    public var hidden: IdentifiedArrayOf<HiddenWindow> { get async { await journal.hidden } }

    package func configure(framePolicy: FrameWritePolicy, settlingWithin timeout: Duration) async {
        await withTaskCancellationShield { _ = try? await operations.withLock { await journal.configure(framePolicy: framePolicy, settlingWithin: timeout) } }
    }

    public func hide(windowID: CGWindowID, displayBounds: CGRect, requiringSpace: Bool = false) async throws(WindowServerError) -> HiddenWindow {
        try await operations.withLock { () async throws(WindowServerError) in try await journal.hide(windowID: windowID, displayBounds: displayBounds, requiringSpace: requiringSpace) }
    }

    public func retainRestoration(windowID: CGWindowID, process: ProcessInstance, originalFrame: CGRect, expectedFrame: CGRect) async throws(WindowServerError) {
        try await operations.withLock { () async throws(WindowServerError) in
            try await journal.retainRestoration(windowID: windowID, process: process, originalFrame: originalFrame, expectedFrame: expectedFrame)
        }
    }

    public func restore(windowID: CGWindowID, targetSpaceID: SpaceRecord.ID? = nil) async throws(WindowServerError) -> HiddenWindow? {
        try await operations.withLock { () async throws(WindowServerError) in try await journal.restore(windowID: windowID, targetSpaceID: targetSpaceID) }
    }

    public func recoverPendingJournal() async throws(WindowServerError) -> [HiddenWindow] {
        try await operations.withLock { () async throws(WindowServerError) in try await journal.recoverPendingJournal() }
    }

    public func shutdown() async throws(WindowServerError) { try await operations.withLock { () async throws(WindowServerError) in try await journal.shutdown() } }

    public func reconcile() async throws(WindowServerError) -> (released: [HiddenWindow], cleanup: WindowServerError?) {
        try await operations.withLock { () async throws(WindowServerError) in try await journal.reconcile() }
    }
}

private actor HiddenWindowJournal {
    private let client: UnmanagedSpaceClient
    private let policy: HidingPolicy
    private var framePolicy: FrameWritePolicy
    private var timeout: Duration
    private let journal: CodableFile<[HiddenWindow]>?
    private let queue = DispatchSerialQueue(label: String(reflecting: UnmanagedSpaceRegistry.self))
    private var space: HiddenWindow.Space?
    private var entries: IdentifiedArrayOf<HiddenWindow> = []
    private var pendingDestruction: Set<HiddenWindow.Space> = []

    init(client: UnmanagedSpaceClient, policy: HidingPolicy, framePolicy: FrameWritePolicy, settlingWithin timeout: Duration, journalURL: URL?) {
        (self.client, self.policy, self.framePolicy, self.timeout) = (client, policy, framePolicy, timeout)
        journal = journalURL.map { url in
            let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes], dateEncodingStrategy: .iso8601)
            return CodableFile(url, format: .json(encoder: encoder, decoder: JSONDecoder(dateDecodingStrategy: .iso8601)))
        }
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

    var hidden: IdentifiedArrayOf<HiddenWindow> { entries.filter { entry in entry.phase == .hidden } }

    func configure(framePolicy: FrameWritePolicy, settlingWithin timeout: Duration) { (self.framePolicy, self.timeout) = (framePolicy, timeout) }

    // --- [HIDING]

    func hide(windowID: CGWindowID, displayBounds: CGRect, requiringSpace: Bool = false) async throws(WindowServerError) -> HiddenWindow {
        try loadJournal()
        let window = try WindowServerError.require(client.window(windowID), or: .absent)
        let prior = entries[id: windowID]
        switch (prior, prior?.placement) {
        case (let entry?, _) where window.identity == entry.identity && (entry.phase == .hiding || entry.phase == .hidden): return try await settleHidden(entry, requiringSpace: requiringSpace)
        case (let entry?, .offscreen?) where window.identity == entry.identity && entry.phase == .prepared: try await settle([], to: nil)
        default:
            try WindowServerError.require(prior.map { client.hasExited($0.identity) } != false, .refused)
            try await settle(prior.map { [$0] } ?? [], to: nil)
        }
        switch policy {
        case .unmanagedSpace(let level): return try await hide(windowID, window: window, inSpaceAt: level)
        case .offscreen(let offscreen):
            try WindowServerError.require(!requiringSpace, .refused)
            return try await hide(windowID, window: window, beside: displayBounds, using: offscreen)
        case .automatic(let level, let offscreen):
            do throws(WindowServerError) { return try await hide(windowID, window: window, inSpaceAt: level) } catch where !requiringSpace && error == WindowServerError(CGError.notImplemented) {
                return try await hide(windowID, window: window, beside: displayBounds, using: offscreen)
            }
        }
    }

    private func hide(_ id: CGWindowID, window: UnmanagedSpaceClient.Window, inSpaceAt level: Int32) async throws(WindowServerError) -> HiddenWindow {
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
            case nil: try await client.create(level, timeout)
            }
        space = owner
        let entry = HiddenWindow(id: id, placement: .space(owner, restore: opening[0]), originalFrame: window.frame, hiddenAt: client.now(), identity: window.identity)
        do throws(WindowServerError) { try prepare(entry) } catch {
            let cleanup = await WindowServerError.failure { () async throws(WindowServerError) in try await release([owner]) }
            throw error.adding([cleanup])
        }
        try submit(revertingTo: [entry]) { () throws(WindowServerError) in try client.change(id, owner.id, .replacing, entry.backend) }
        return try await settleHidden(entry, requiringSpace: true)
    }

    private func hide(_ id: CGWindowID, window: UnmanagedSpaceClient.Window, beside display: CGRect, using offscreen: HidingPolicy.Offscreen) async throws(WindowServerError) -> HiddenWindow {
        let frame = try WindowServerError.require(client.frame(id, window.identity.process.pid), or: .unanswered)
        try WindowServerError.require(frame.isFiniteNonEmpty, .unanswered)
        let hidden = try offscreen.frame(for: frame.size, beside: display, avoiding: client.displays().filter { $0 != display })
        let entry = HiddenWindow(id: id, placement: .offscreen(frame: hidden), originalFrame: frame, hiddenAt: client.now(), identity: window.identity)
        try prepare(entry)
        return try await settleHidden(entry, requiringSpace: false, written: write(hidden, revertingTo: entry))
    }

    private func prepare(_ entry: HiddenWindow) throws(WindowServerError) {
        try store([entry])
        try requireIdentity(of: entry)
        try WindowServerError.require(entry.placement.space.map(client.owns) != false, .unanswered)
        try record(.hiding, for: [entry])
    }

    private func settleHidden(_ entry: HiddenWindow, requiringSpace: Bool, written: CGRect? = nil) async throws(WindowServerError) -> HiddenWindow {
        var settled = entry.advanced(to: .hidden)
        switch entry.placement {
        case .space(let space, let restore): try await requireMembership(of: entry.id, to: space.id, excluding: restore, backend: space.backend)
        case .offscreen(let hidden), .displaced(let hidden):
            try WindowServerError.require(!requiringSpace, .refused)
            let observed = try written == nil ? client.frame(entry.id, entry.identity.process.pid) : written
            try WindowServerError.require(observed.map { framePolicy.matches($0, expected: hidden) } == true, .readBack(observed.map(AttributeScalar.rect)))
            settled.placement = written.map { .offscreen(frame: $0) } ?? entry.placement
        }
        try requireIdentity(of: entry)
        try store([settled])
        return settled
    }

    // --- [RECOVERY]

    func retainRestoration(windowID: CGWindowID, process: ProcessInstance, originalFrame: CGRect, expectedFrame: CGRect) throws(WindowServerError) {
        try WindowServerError.require(originalFrame.isFiniteNonEmpty, .invalidValue(.rect(originalFrame)))
        let session = try client.session()
        let displaced = try client.window(windowID).map { window throws(WindowServerError) -> [HiddenWindow] in
            let identity = window.identity
            try WindowServerError.require(identity.session == session && identity.process == process && identity.connection > 0, .refused)
            try loadJournal()
            let prior = entries[id: windowID]
            switch prior?.placement {
            case .displaced? where prior?.identity == identity && prior?.originalFrame == originalFrame: return []
            case .some: throw .refused
            case nil where framePolicy.matches(window.frame, expected: originalFrame): return []
            case nil:
                try WindowServerError.require(window.frame.isFiniteNonEmpty, .unanswered)
                try WindowServerError.require(framePolicy.matches(window.frame, expected: expectedFrame), .readBack(.rect(window.frame)))
                return [HiddenWindow(id: windowID, placement: .displaced(frame: window.frame), originalFrame: originalFrame, hiddenAt: client.now(), identity: identity)]
            }
        }
        try store(displaced ?? [])
    }

    func restore(windowID: CGWindowID, targetSpaceID: SpaceRecord.ID? = nil) async throws(WindowServerError) -> HiddenWindow? {
        try loadJournal()
        return try await settle(entries[id: windowID].map { [$0] } ?? [], to: targetSpaceID).first
    }

    func recoverPendingJournal() async throws(WindowServerError) -> [HiddenWindow] {
        try loadJournal()
        return try await settle(entries.elements, to: nil)
    }

    func shutdown() async throws(WindowServerError) { try await settle(entries.elements, to: nil) }

    func reconcile() async throws(WindowServerError) -> (released: [HiddenWindow], cleanup: WindowServerError?) {
        let missing = Set(entries.compactMap(\.placement.space)).filter { space in client.spaceExists(space.id, space.backend) == false }
        let session = try missing.isEmpty ? nil : client.session()
        let released = try entries.elements.filter { entry throws(WindowServerError) in
            switch entry.placement.space {
            case let space? where missing.contains(space) && !isForeign(entry, to: session):
                let isPresent = try client.window(entry.id)?.identity == entry.identity
                return !isPresent || client.membership(entry.id, space.backend)?.contains { id in id != 0 && id != space.id } == true
            case .some, nil: return false
            }
        }
        let unflushed = WindowServerError.failure { () throws(WindowServerError) in try update { journal in released.forEach { entry in journal[id: entry.id] = nil } } }
        try WindowServerError.require(released.allSatisfy { entries[id: $0.id] == nil }, unflushed ?? .unanswered)
        let unreleased = await WindowServerError.failure { () async throws(WindowServerError) in try await release(missing) }
        return (released, WindowServerError([unflushed, unreleased]))
    }

    @discardableResult private func settle(_ pending: [HiddenWindow], to destination: SpaceRecord.ID?) async throws(WindowServerError) -> [HiddenWindow] {
        let session = try pending.isEmpty ? nil : client.session()
        do throws(WindowServerError) {
            return try await WindowServerError.withCleanup { () async throws(WindowServerError) in
                let results = await Array(pending.async.map { [self] entry in await Result { () async throws(WindowServerError) in try await self.settle(entry, to: destination, in: session) } })
                return try results.mapCollectingErrors { result throws(WindowServerError) in try result.get() }.compactMap(\.self)
            } cleanup: { () async throws(WindowServerError) in
                try await release(Set(pending.compactMap(\.placement.space)))
            }
        } catch { throw .recoveryPending(error.errors) }
    }

    private func settle(_ entry: HiddenWindow, to destination: SpaceRecord.ID?, in session: Int32?) async throws(WindowServerError) -> HiddenWindow? {
        try WindowServerError.require(!isForeign(entry, to: session), .refused)
        switch entry.phase {
        case _ where entry.identity.session != session && entry.placement.space.map(client.owns) != true:
            try update { entries in entries[id: entry.id] = nil }
            return nil
        case .cleanupPending: return nil
        case .prepared, .hiding, .hidden, .restoring:
            let restored = try await restore(entry, to: destination)
            let isLast = entry.placement.space.map { space in !entries.contains { $0.id != entry.id && $0.identity.session == session && $0.placement.space == space && $0.phase != .cleanupPending } }
            try update { entries in entries[id: entry.id] = isLast == true ? entry.advanced(to: .cleanupPending) : nil }
            return restored
        }
    }

    private func restore(_ entry: HiddenWindow, to destination: SpaceRecord.ID?) async throws(WindowServerError) -> HiddenWindow? {
        let window = try client.window(entry.id)
        switch (entry.placement, entry.phase) {
        case _ where window?.identity != entry.identity: return nil
        case (.displaced(let source), _): try restoreFrame(of: entry, from: source, observed: window?.frame)
        case (.offscreen, .prepared): return entry
        case (.offscreen(let hidden), _): try restoreFrame(of: entry, from: hidden, observed: client.frame(entry.id, entry.identity.process.pid))
        case (.space(let space, _), .restoring(let requested)): try await requireMembership(of: entry.id, to: requested, excluding: space.id, backend: space.backend)
        case (.space(let space, let original), .hiding):
            try await requireMembership(of: entry.id, to: space.id, excluding: original, backend: space.backend)
            try await withdraw(entry, from: space, to: destination ?? original)
        case (.space(let space, let original), _): try await withdraw(entry, from: space, to: destination ?? original)
        }
        try requireIdentity(of: entry)
        return entry
    }

    private func restoreFrame(of entry: HiddenWindow, from source: CGRect, observed: CGRect?) throws(WindowServerError) {
        let original = entry.originalFrame
        switch (entry.phase, observed) {
        case (let phase, let frame?) where framePolicy.matches(frame, expected: original): try WindowServerError.require(phase != .hiding, .unansweredMayHaveRun)
        case (.restoring, _): throw .unansweredMayHaveRun
        case (_, let frame?) where framePolicy.matches(frame, expected: source):
            try requireIdentity(of: entry)
            try record(.restoring(space: nil), for: [entry])
            let written = try write(original, revertingTo: entry)
            try WindowServerError.require(written.isFiniteNonEmpty, .unansweredMayHaveRun)
            try WindowServerError.require(framePolicy.matches(written, expected: original), .readBack(.rect(written)))
        case (.prepared, let frame?) where frame.isFiniteNonEmpty: throw .readBack(.rect(frame))
        case (.prepared, _): throw .unanswered
        default: throw .unansweredMayHaveRun
        }
    }

    private func withdraw(_ entry: HiddenWindow, from space: HiddenWindow.Space, to target: SpaceRecord.ID?) async throws(WindowServerError) {
        try WindowServerError.require(target != space.id && target != 0, .refused)
        let present = try WindowServerError.require(client.membership(entry.id, space.backend), or: .unanswered)
        switch present.firstIndex(of: space.id) {
        case nil: try WindowServerError.require(target.map { Set(present) == [$0] } ?? !present.isEmpty, .unansweredMayHaveRun)
        case .some:
            try WindowServerError.require(client.owns(space), .refused)
            try WindowServerError.require(target == nil ? present.count > 1 : present.count == 1, .unanswered)
            let change: skylight_space_membership = try target.map { id throws(WindowServerError) in try client.isManaged(id) ? .moving : .replacing } ?? .removing
            try requireIdentity(of: entry)
            try record(.restoring(space: target), for: [entry])
            try submit(revertingTo: [entry]) { () throws(WindowServerError) in try client.change(entry.id, target ?? space.id, change, entry.backend) }
            try await requireMembership(of: entry.id, to: target, excluding: space.id, backend: space.backend)
        }
    }

    // --- [REMOVAL]

    private func release(_ candidates: Set<HiddenWindow.Space>) async throws(WindowServerError) {
        let session = try entries.contains { $0.placement.space != nil } ? client.session() : nil
        let requested = space.map { candidates.union([$0]) } ?? candidates
        let unused = requested.subtracting(
            entries.compactMap { entry in entry.placement.space.flatMap { space in requested.contains(space) && (entry.phase != .cleanupPending || isForeign(entry, to: session)) ? space : nil } })
        let failures = await Array(
            unused.sorted { $0.id < $1.id }.async.map { [self] space in await WindowServerError.failure { () async throws(WindowServerError) in try await self.destroy(space) } })
        try WindowServerError(failures)?.raise()
    }

    private func destroy(_ space: HiddenWindow.Space) async throws(WindowServerError) {
        let held = entries.filter { entry in entry.placement.space == space }.elements
        let isSubmitted = pendingDestruction.contains(space) || held.contains { entry in entry.removalSubmitted == true }
        switch (client.spaceExists(space.id, space.backend), isSubmitted) {
        case (false?, _), (_, true): try await requireAbsence(of: space)
        case (nil, false): throw .unanswered
        case (true?, false):
            try WindowServerError.require(client.owns(space), .unanswered)
            try record(.cleanupPending, for: held, submittingRemoval: true)
            try submit(revertingTo: held) { () throws(WindowServerError) in try client.destroy(space) }
            pendingDestruction.insert(space)
            try await requireAbsence(of: space)
        }
        try retire(space)
    }

    private func retire(_ space: HiddenWindow.Space) throws(WindowServerError) {
        try update { entries in entries.removeAll { entry in entry.placement.space == space } }
        pendingDestruction.remove(space)
        self.space = self.space == space ? nil : self.space
    }

    private func requireAbsence(of space: HiddenWindow.Space) async throws(WindowServerError) {
        try await ContinuousClock().confirm(within: timeout) { [client] in client.spaceExists(space.id, space.backend) == false }
    }

    // --- [SETTLEMENT]

    private func write(_ frame: CGRect, revertingTo prior: HiddenWindow) throws(WindowServerError) -> CGRect {
        do throws(WindowServerError) { return try client.write(prior.id, prior.identity.process.pid, frame, framePolicy) } catch {
            throw error.mayHaveMoved ? error : reverting(to: [prior], after: error)
        }
    }

    private func submit(revertingTo prior: [HiddenWindow], _ operation: () throws(WindowServerError) -> Void) throws(WindowServerError) {
        do throws(WindowServerError) { try operation() } catch where error == .unansweredMayHaveRun { return } catch { throw reverting(to: prior, after: error) }
    }

    private func reverting(to prior: [HiddenWindow], after failure: WindowServerError) -> WindowServerError {
        failure.adding([WindowServerError.failure { () throws(WindowServerError) in try store(prior) }])
    }

    private func isForeign(_ entry: HiddenWindow, to session: Int32?) -> Bool { entry.identity.session != session && !client.hasExited(entry.identity) }
    private func requireIdentity(of entry: HiddenWindow) throws(WindowServerError) { try WindowServerError.require(client.window(entry.id)?.identity == entry.identity, .absent) }

    private func requireMembership(of id: CGWindowID, to destination: SpaceRecord.ID?, excluding source: SpaceRecord.ID?, backend: skylight_space_backend) async throws(WindowServerError) {
        try await ContinuousClock().confirm(within: timeout) { [client] in
            let present = Set(client.membership(id, backend) ?? [])
            return !present.isEmpty && destination.map { present == [$0] } != false && source.map(present.contains) != true
        }
    }

    // --- [JOURNAL]

    private func loadJournal() throws(WindowServerError) {
        do throws(FileError) {
            let stored: [HiddenWindow] = try journal?.read() ?? []
            entries = IdentifiedArray(entries.elements + stored) { existing, _ in existing }
        } catch .decoding(let cause, _) {
            _ = try WindowServerError.catching { try journal?.url.remove() }
            throw .recoveryPending([WindowServerError(classifying: cause)])
        } catch { throw WindowServerError(classifying: error) }
    }

    private func record(_ phase: HiddenWindow.Phase, for prior: [HiddenWindow], submittingRemoval: Bool? = nil) throws(WindowServerError) {
        do throws(WindowServerError) { try store(prior.map { entry in entry.advanced(to: phase, submittingRemoval: submittingRemoval) }) } catch { throw reverting(to: prior, after: error) }
    }

    private func store(_ changed: [HiddenWindow]) throws(WindowServerError) { try update { entries in changed.forEach { entry in entries[id: entry.id] = entry } } }

    private func update(_ change: (inout IdentifiedArrayOf<HiddenWindow>) -> Void) throws(WindowServerError) {
        var updated = entries
        change(&updated)
        let failure = updated == entries ? nil : FileError.failure { () throws(FileError) in try journal?.write(updated.elements) }
        let isStored = failure.map { error in error.committedReplacement != nil } ?? true
        entries = isStored ? updated : entries
        try failure.map(WindowServerError.init(classifying:))?.raise()
    }
}

struct UnmanagedSpaceClient: Sendable {
    struct Window: Sendable {
        let identity: HiddenWindow.Identity
        let frame: CGRect
        var isSticky: Bool? = false
    }

    var session: @Sendable () throws(WindowServerError) -> Int32
    var hasExited: @Sendable (HiddenWindow.Identity) -> Bool
    var window: @Sendable (CGWindowID) throws(WindowServerError) -> Window?
    var membership: @Sendable (CGWindowID, skylight_space_backend) -> [SpaceRecord.ID]?
    var spaceExists: @Sendable (SpaceRecord.ID, skylight_space_backend) -> Bool?
    var owns: @Sendable (HiddenWindow.Space) -> Bool
    var create: @Sendable (Int32, Duration) async throws(WindowServerError) -> HiddenWindow.Space
    var destroy: @Sendable (HiddenWindow.Space) throws(WindowServerError) -> Void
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
                    let identity = try HiddenWindow.Identity(session: session.get(), process: transport.processInstance(record.ownerPID), connection: record.ownerConnection)
                    return Window(identity: identity, frame: record.bounds, isSticky: record.isSticky)
                }
            }, membership: { windowID, backend in SpaceRecord.membership(of: windowID, on: shared, backend: backend) },
            spaceExists: { id, backend in SpaceRecord.presence(of: id, on: shared, backend: backend) },
            owns: { space in SLSConnectionID(shared).spaceCopyName(space.id.rawValue, backend: space.backend) as String? == space.token.uuidString },
            create: { level, timeout async throws(WindowServerError) in
                try connection.requireOpen()
                let token = UUID()
                let created = try OwnedSpace(on: shared, kind: .unmanaged(level: level), recoveryName: token.uuidString)
                let creation = created.creation
                try await ContinuousClock().confirm(within: timeout) { creation.isConfirmed() }
                return HiddenWindow.Space(id: created.persist().id, token: token, bridged: creation.backend == .fallback)
            },
            destroy: { space throws(WindowServerError) in
                try submit { SLSConnectionID(shared).spaceDestroy(space.id.rawValue, backend: space.backend, recoveryName: space.token.uuidString as CFString) }
            }, change: { windowID, spaceID, membership, backend throws(WindowServerError) in try submit { transport.changeMembership(shared, [windowID], [spaceID], membership, backend) } },
            frame: connection.windowAccess.frame, write: { windowID, pid, frame, policy throws(WindowServerError) in try connection.frameWriter.write(frame, to: windowID, pid: pid, policy: policy) },
            displays: { () throws(WindowServerError) in try WindowServerError.catching { try Display.ids().map(\.bounds) } },
            isManaged: { id throws(WindowServerError) in
                let kind = try connection.withQueryConnection { query throws(WindowServerError) in try transport.spacesForChange([id], on: query)[id]?.kind }
                switch kind {
                case .unmanaged?: return false
                case .desktop?, .fullscreen?, .tiled?: return true
                case nil: throw .unanswered
                case .system?, .unknown?: throw .refused
                }
            })
    }
}
