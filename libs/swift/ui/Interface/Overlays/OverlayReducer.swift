internal import Algorithms
internal import CasePathsCore
public import Foundation
internal import HashTreeCollections
public import IdentifiedCollections
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public enum OverlayPanelExposure: Equatable, Sendable {
    case hidden
    case visible(acceptsInput: Bool, activity: RenderActivity)
}

public enum OverlayInstallation: Equatable, Hashable, Sendable {
    case pending
    case installed
    case detached
}

public enum OverlayEvent: Equatable, Sendable {
    case submit(OverlayRequestState, now: OverlayInstant)
    case install(id: UUID, mountID: UUID, now: OverlayInstant)
    case didPresent(id: UUID, mountID: UUID, now: OverlayInstant)
    case didRemove(id: UUID, mountID: UUID, now: OverlayInstant)
    case requestDismiss(id: UUID, reason: OverlayCloseReason, disablesAnimations: Bool, now: OverlayInstant)
    case interact(id: UUID, mountID: UUID, reason: OverlayCloseReason, now: OverlayInstant)
    case requestDismissUnlessBeingReplaced(id: UUID, now: OverlayInstant)
    case dismissAll(lane: OverlayLane?, disablesAnimations: Bool = false, now: OverlayInstant)
    case escapePressed(mountID: UUID, now: OverlayInstant)
    case panelEscapePressed(id: UUID, now: OverlayInstant)
    case disarmEscape(id: UUID)
    case closeVetoResolved(id: UUID, reason: OverlayCloseReason, decision: OverlayCloseDecision, now: OverlayInstant)
    case hoverChanged(id: UUID, isHovered: Bool, mountID: UUID, now: OverlayInstant)
    case cancel(id: UUID, disablesAnimations: Bool = true, now: OverlayInstant)
    case panelExposure(id: UUID, OverlayPanelExposure, now: OverlayInstant)
    case readingHeldChanged(id: UUID, isHeld: Bool, now: OverlayInstant)
    case wakeupFired(now: OverlayInstant)
    case attach(mountID: UUID, isActive: Bool, clickThrough: Bool, activity: RenderActivity? = nil, now: OverlayInstant)
    case setActive(isActive: Bool, clickThrough: Bool, mountID: UUID, activity: RenderActivity? = nil, now: OverlayInstant)
    case detach(mountID: UUID, now: OverlayInstant)
    case setSuspended(Bool, now: OverlayInstant)
    case setRenderActivity(RenderActivity, now: OverlayInstant)
    case acquireLease(id: UUID, lane: OverlayLane, priority: Int, now: OverlayInstant)
    case releaseLease(id: UUID, now: OverlayInstant)
    case invalidate(now: OverlayInstant)
    case ownerReleased(now: OverlayInstant)

    var timestamp: OverlayInstant? {
        switch self {
        case .submit(_, let now), .install(_, _, let now), .didPresent(_, _, let now), .didRemove(_, _, let now), .requestDismiss(_, _, _, let now), .interact(_, _, _, let now),
            .requestDismissUnlessBeingReplaced(_, let now), .dismissAll(_, _, let now), .escapePressed(_, let now), .panelEscapePressed(_, let now), .closeVetoResolved(_, _, _, let now),
            .hoverChanged(_, _, _, let now), .cancel(_, _, let now), .panelExposure(_, _, let now), .readingHeldChanged(_, _, let now), .wakeupFired(let now), .attach(_, _, _, _, let now),
            .setActive(_, _, _, _, let now), .detach(_, let now), .setSuspended(_, let now), .setRenderActivity(_, let now), .acquireLease(_, _, _, let now), .releaseLease(_, let now),
            .invalidate(let now), .ownerReleased(let now):
            now
        case .disarmEscape: nil
        }
    }
}

public enum OverlayEffect: Equatable, Sendable {
    case resolveHandle(id: UUID, outcome: OverlayEndReason)
    case publishPhase(id: UUID, phase: OverlayLifecyclePhase)
    case publishLane(OverlayLane)
    case publishBand(OverlayBand)
    case presented(id: UUID)
    case publishCanvas
    case publishEscapeArmed(id: UUID, isArmed: Bool)
    case presentBackend(id: UUID, backend: OverlayBackend, placement: OverlayPlacement)
    case dismissBackend(id: UUID, animated: Bool)
    case postAnnouncement(AttributedString)
    case announceEscapeArmed
    case scheduleWakeup(at: OverlayInstant?)
    case evaluateCloseVeto(id: UUID, reason: OverlayCloseReason)
    case publishEvent(OverlayControllerEvent)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct OverlayRequestState: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let lane: OverlayLane
    public let band: OverlayBand
    public let backend: OverlayBackend
    public let placement: OverlayPlacement
    public let priority: Int
    public var position: UInt64
    public var eligibleAt: OverlayInstant
    public let delay: Duration
    public let debounceKey: String?
    public let debounce: Duration
    public let queue: OverlayQueue
    public let refillDelay: Duration
    public let timeout: Duration?
    public let interaction: OverlayInteraction
    public let allowsInteractiveDismissal: Bool
    public let requiresTwoStageEscape: Bool
    public let hasCloseVeto: Bool
    public let announcement: AttributedString?
    public var replacement: OverlayReplacementMode?
    public let parentID: UUID?
    public let entranceDisablesAnimations: Bool

    public init(
        id: UUID, lane: OverlayLane, band: OverlayBand, backend: OverlayBackend, placement: OverlayPlacement, priority: Int, queue: OverlayQueue, interaction: OverlayInteraction, position: UInt64 = 0,
        eligibleAt: OverlayInstant = OverlayInstant(), delay: Duration = .zero, debounceKey: String? = nil, debounce: Duration = .zero, refillDelay: Duration = .zero, timeout: Duration? = nil,
        allowsInteractiveDismissal: Bool = true, requiresTwoStageEscape: Bool = false, hasCloseVeto: Bool = false, announcement: AttributedString? = nil, replacement: OverlayReplacementMode? = nil,
        parentID: UUID? = nil, entranceDisablesAnimations: Bool = false
    ) {
        self.id = id
        self.lane = lane
        self.band = band
        self.backend = backend
        self.placement = placement
        self.priority = priority
        self.position = position
        self.eligibleAt = eligibleAt
        self.delay = max(.zero, delay)
        self.debounceKey = debounceKey
        self.debounce = max(.zero, debounce)
        self.queue = queue
        self.refillDelay = max(.zero, refillDelay)
        self.timeout = timeout.map { max(.zero, $0) }
        self.interaction = interaction
        self.allowsInteractiveDismissal = allowsInteractiveDismissal
        self.requiresTwoStageEscape = requiresTwoStageEscape
        self.hasCloseVeto = hasCloseVeto
        self.announcement = announcement
        self.replacement = replacement
        self.parentID = parentID
        self.entranceDisablesAnimations = entranceDisablesAnimations
    }

    public func isOrderedBefore(_ other: Self, order: OverlayDisplayOrder) -> Bool {
        switch order {
        case .fifo: position < other.position
        case .lifo: position > other.position
        case .priority: priority == other.priority ? position < other.position : priority > other.priority
        }
    }
}

private enum OverlayBudget: Equatable, Sendable {
    case paused(Duration)
    case running(until: OverlayInstant)

    var deadline: OverlayInstant? {
        switch self {
        case .running(let deadline): deadline
        case .paused: nil
        }
    }

    func remaining(at now: OverlayInstant) -> Duration {
        switch self {
        case .paused(let duration): duration
        case .running(let deadline): max(.zero, now.duration(to: deadline))
        }
    }

    func advancing(_ advances: Bool, now: OverlayInstant) -> Self {
        switch (self, advances) {
        case (.paused(let duration), true): .running(until: now.advanced(by: duration))
        case (.running, false): .paused(remaining(at: now))
        case (.paused, false), (.running, true): self
        }
    }
}

struct OverlayRoute: Hashable, Sendable {
    let lane: OverlayLane
    let parentID: UUID?
}

public struct OverlaySlotEntry: Identifiable, Equatable, Sendable {
    fileprivate struct Veto: Equatable, Sendable {
        var wasPresented: Bool
        let disablesAnimations: Bool
    }

    public let request: OverlayRequestState
    public fileprivate(set) var phase: OverlayLifecyclePhase
    public fileprivate(set) var installation: OverlayInstallation
    public fileprivate(set) var isHovered = false
    public fileprivate(set) var isReadingHeld = false
    public fileprivate(set) var isEscapeArmed = false
    public fileprivate(set) var exitDisablesAnimations = false
    fileprivate var holdsReplacedSlot = false
    fileprivate var timeout: OverlayBudget?
    fileprivate var panelExposure: OverlayPanelExposure?
    fileprivate var pendingAnnouncement: AttributedString?
    fileprivate var veto: Veto?
    fileprivate(set) var closeRequest: OverlayCloseReason?

    public var id: UUID { request.id }
    public var isInstalled: Bool { installation == .installed }
    public var entranceDisablesAnimations: Bool { request.entranceDisablesAnimations }
    var needsEntranceCompletion: Bool { phase == .presenting || veto?.wasPresented == false }

    public init(request: OverlayRequestState, phase: OverlayLifecyclePhase = .presenting) {
        self.request = request
        self.phase = phase
        self.installation = .pending
        self.timeout = request.timeout.map(OverlayBudget.paused)
        self.pendingAnnouncement = request.announcement
    }
}

public struct OverlayLeaseRecord: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let lane: OverlayLane
    public let priority: Int
}

private struct OverlayRouteState: Equatable, Sendable {
    var slots: OrderedDictionary<UUID, IdentifiedArrayOf<OverlaySlotEntry>> = [:]
    var waiting: IdentifiedArrayOf<OverlayRequestState> = []
    var refill: OverlayBudget?

    var entries: some Sequence<OverlaySlotEntry> { slots.values.joined() }
    var isEmpty: Bool { slots.isEmpty && waiting.isEmpty }
    var hasOrdinaryWaiter: Bool { waiting.contains { request in request.replacement == nil } }
    var earliestPosition: UInt64 { (entries.map(\.request.position) + waiting.map(\.position)).min() ?? .max }

    func queue(fallback: OverlayQueue) -> OverlayQueue { entries.first(where: \.phase.isLive)?.request.queue ?? slots.values.first?.first?.request.queue ?? waiting.first?.queue ?? fallback }

    func occupiedSlots(policy: OverlayQueue) -> Int {
        policy.waitsForDepartureFinish ? slots.count : slots.values.count { entries in entries.contains { entry in entry.phase.isLive || entry.holdsReplacedSlot } }
    }

    func slot(containing id: UUID) -> UUID? { slots.first { _, entries in entries[id: id] != nil }?.key }

    func waitingReplacement(of id: UUID) -> OverlayRequestState? { waiting.first { request in request.replacement?.targetID == id } }
}

public struct OverlaySnapshot: Equatable, Sendable {
    public struct EntrySnapshot: Equatable, Sendable {
        public let id: UUID
        public let lane: OverlayLane
        public let band: OverlayBand
        public let phase: OverlayLifecyclePhase
        public let priority: Int
        public let isEscapeArmed: Bool
        public let isHovered: Bool
        public let isReadingHeld: Bool
        public let remainingTimeout: Duration?
    }

    public struct LaneSnapshot: Equatable, Sendable {
        public let active: [EntrySnapshot]
        public let queued: [UUID]
        public let leases: [OverlayLeaseRecord]
    }

    public let mountID: UUID?
    public let activationID: UInt64?
    public let isWindowActive: Bool
    public let clickThrough: Bool
    public let isSuspended: Bool
    public let renderActivity: RenderActivity
    public let isInvalidated: Bool
    public let lanes: [OverlayLane: LaneSnapshot]
}

public struct OverlayReducerState: Equatable, Sendable {
    fileprivate struct CanvasProjection: Equatable {
        let mountID: UUID?
        let activationID: UInt64?
        let acceptsInput: Bool
        let renderActivity: RenderActivity
        let isSuspended: Bool
        let isInvalidated: Bool
        let backdropOwnerID: UUID?
        let backdropDisablesAnimations: Bool
        let modalID: UUID?
        let topEntryID: UUID?
    }

    public let defaultQueue: OverlayQueue?
    public let defaultRefillDelay: Duration
    public fileprivate(set) var mountID: UUID?
    public fileprivate(set) var activationID: UInt64?
    public fileprivate(set) var clickThrough = false
    public fileprivate(set) var isSuspended = false
    public fileprivate(set) var renderActivity: RenderActivity = .active
    public fileprivate(set) var isInvalidated = false
    public fileprivate(set) var leases: IdentifiedArrayOf<OverlayLeaseRecord> = []
    public fileprivate(set) var backdropDisablesAnimations = false
    public fileprivate(set) var lastScheduledWakeup: OverlayInstant?

    fileprivate var routes: TreeDictionary<OverlayRoute, OverlayRouteState> = [:]
    fileprivate var nextPosition: UInt64 = 0
    fileprivate var nextActivation: UInt64 = 0
    fileprivate var time = OverlayInstant()

    public init(defaultQueue: OverlayQueue? = nil, defaultRefillDelay: Duration = .zero) {
        self.defaultQueue = defaultQueue
        self.defaultRefillDelay = max(.zero, defaultRefillDelay)
    }

    public var isPresentationActive: Bool { activationID != nil }

    public var acceptsInput: Bool { isPresentationActive && !clickThrough }

    public var isEffectivelyActive: Bool { isPresentationActive && !isSuspended && !renderActivity.isPaused }

    public var currentModal: OverlaySlotEntry? { frontmost { $0.phase.isLive && $0.request.interaction.isModal } }

    public var currentBackdropOwner: OverlaySlotEntry? { currentModal ?? frontmost(where: \.request.interaction.isModal) }

    public var topInteractiveEntry: OverlaySlotEntry? { topInteractiveEntry(blockedBy: currentModal?.id) }

    public var orderedEntries: [OverlaySlotEntry] { entriesWithSlots.map(\.entry).sorted(by: Self.rendersBehind) }

    var entriesWithSlots: some Sequence<(slotID: UUID, entry: OverlaySlotEntry)> {
        routes.values.lazy.flatMap { route in route.slots.lazy.flatMap { slot, entries in entries.lazy.map { (slotID: slot, entry: $0) } } }
    }

    fileprivate var orderedRoutes: [(key: OverlayRoute, value: OverlayRouteState)] {
        routes.sorted { lhs, rhs in (lhs.value.earliestPosition, lhs.key.lane.rawValue) < (rhs.value.earliestPosition, rhs.key.lane.rawValue) }
    }

    fileprivate var canvasProjection: CanvasProjection {
        let modal = currentModal?.id
        return CanvasProjection(
            mountID: mountID, activationID: activationID, acceptsInput: acceptsInput, renderActivity: renderActivity, isSuspended: isSuspended, isInvalidated: isInvalidated,
            backdropOwnerID: modal ?? frontmost(where: \.request.interaction.isModal)?.id, backdropDisablesAnimations: backdropDisablesAnimations, modalID: modal,
            topEntryID: topInteractiveEntry(blockedBy: modal)?.id)
    }

    private static func rendersBehind(_ lhs: OverlaySlotEntry, _ rhs: OverlaySlotEntry) -> Bool { (lhs.request.band, lhs.request.position) < (rhs.request.band, rhs.request.position) }

    private func frontmost(where includes: @escaping (OverlaySlotEntry) -> Bool) -> OverlaySlotEntry? {
        entriesWithSlots.lazy.map(\.entry).filter { entry in entry.request.backend == .inWindow && entry.isInstalled && includes(entry) }.max(by: Self.rendersBehind)
    }

    private func topInteractiveEntry(blockedBy modal: UUID?) -> OverlaySlotEntry? {
        frontmost { entry in entry.phase.isLive && entry.request.interaction.acceptsInput && !isBlocked(entry.id, by: modal) }
    }

    func isBlocked(_ id: UUID, by modalID: UUID?) -> Bool { modalID.map { modal in modal != id && !ancestors(of: id).contains(modal) } ?? false }

    fileprivate func exposure(of entry: OverlaySlotEntry, blockedBy modal: UUID?) -> OverlayPanelExposure {
        switch entry.panelExposure {
        case let native?: native
        case nil where !isPresentationActive || (entry.request.backend == .inWindow && isBlocked(entry.id, by: modal)): .hidden
        case nil: .visible(acceptsInput: acceptsInput, activity: renderActivity)
        }
    }

    fileprivate func ancestors(of id: UUID) -> some Sequence<UUID> { sequence(first: id) { entry(id: $0)?.request.parentID }.dropFirst() }

    public func highestLeasePriority(in lane: OverlayLane) -> Int? { leases.lazy.filter { lease in lease.lane == lane }.map(\.priority).max() }

    public func laneSnapshot(for lane: OverlayLane) -> OverlaySnapshot.LaneSnapshot { laneSnapshot(for: lane, at: time) }

    private func laneSnapshot(for lane: OverlayLane, at instant: OverlayInstant) -> OverlaySnapshot.LaneSnapshot {
        let matching = routes.filter { route, _ in route.lane == lane }.values
        let active = matching.flatMap(\.entries).map { entry in
            OverlaySnapshot.EntrySnapshot(
                id: entry.id, lane: lane, band: entry.request.band, phase: entry.phase, priority: entry.request.priority, isEscapeArmed: entry.isEscapeArmed, isHovered: entry.isHovered,
                isReadingHeld: entry.isReadingHeld, remainingTimeout: entry.timeout?.remaining(at: instant))
        }
        return OverlaySnapshot.LaneSnapshot(
            active: active, queued: matching.flatMap(\.waiting).sorted { lhs, rhs in lhs.position < rhs.position }.map(\.id), leases: leases.filter { lease in lease.lane == lane })
    }

    public func snapshot() -> OverlaySnapshot { snapshot(at: time) }

    func snapshot(at instant: OverlayInstant) -> OverlaySnapshot {
        let activeLanes = Set(routes.keys.map(\.lane)).union(leases.map(\.lane))
        return OverlaySnapshot(
            mountID: mountID, activationID: activationID, isWindowActive: acceptsInput, clickThrough: clickThrough, isSuspended: isSuspended, renderActivity: renderActivity,
            isInvalidated: isInvalidated, lanes: Dictionary(uniqueKeysWithValues: activeLanes.map { lane in (lane, laneSnapshot(for: lane, at: max(instant, time))) }))
    }

    public func entry(id: UUID) -> OverlaySlotEntry? { location(of: id).flatMap { address in routes[address.route]?.slots[address.slotID]?[id: id] } }

    public func waitingRequest(id: UUID) -> OverlayRequestState? { route(waitingFor: id).flatMap { routes[$0]?.waiting[id: id] } }

    fileprivate func route(waitingFor id: UUID) -> OverlayRoute? { routes.first { _, route in route.waiting[id: id] != nil }?.key }

    fileprivate func location(of id: UUID) -> (route: OverlayRoute, slotID: UUID)? { routes.firstNonNil { route, state in state.slot(containing: id).map { (route, $0) } } }

    fileprivate func isBeingReplaced(_ id: UUID) -> Bool {
        let location = location(of: id)
        let queue = location.flatMap { address in routes[address.route] }
        let successors = location.flatMap { address in queue?.slots[address.slotID] }?.reversed().prefix { entry in entry.id != id }
        return queue?.waitingReplacement(of: id) != nil || successors?.contains(where: \.phase.isLive) == true
    }

    fileprivate mutating func replace(_ entry: OverlaySlotEntry, at location: (route: OverlayRoute, slotID: UUID)) { routes[location.route]?.slots[location.slotID]?[id: entry.id] = entry }

    fileprivate mutating func activate(_ active: Bool) {
        switch (active, activationID) {
        case (true, nil):
            nextActivation &+= 1
            activationID = nextActivation
        case (false, _): activationID = nil
        case (true, .some): break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum OverlayReducer: Sendable {
    public static func reduce(_ state: inout OverlayReducerState, event: OverlayEvent) -> [OverlayEffect] {
        let before = state.canvasProjection
        var reduction = Reduction(state: state)
        reduction.apply(event)
        let after = reduction.state.canvasProjection
        switch before.topEntryID {
        case let previous? where after.topEntryID != previous || (before.acceptsInput && !after.acceptsInput): reduction.setEscapeArmed(id: previous, isArmed: false)
        default: break
        }
        let canvas = before == after ? [] : [OverlayEffect.publishCanvas]
        let bands = reduction.touchedLanes.isEmpty ? [] : changedBands(from: state.entriesWithSlots.map(\.entry), to: reduction.state.entriesWithSlots.map(\.entry))
        let wakeup = reduction.scheduleWakeup()
        state = reduction.state
        return reduction.effects + reduction.touchedLanes.map(OverlayEffect.publishLane) + bands + canvas + wakeup
    }

    private static func changedBands(from before: [OverlaySlotEntry], to after: [OverlaySlotEntry]) -> [OverlayEffect] {
        let previous = Dictionary(
            grouping: before.filter { entry in entry.request.backend == .inWindow }.sorted { first, second in first.request.position < second.request.position }, by: \.request.band)
        let current = Dictionary(
            grouping: after.filter { entry in entry.request.backend == .inWindow }.sorted { first, second in first.request.position < second.request.position }, by: \.request.band)
        return OverlayBand.allCases.compactMap { band in previous[band] == current[band] ? nil : .publishBand(band) }
    }

    private struct Reduction {
        var state: OverlayReducerState
        var effects: [OverlayEffect] = []
        var touchedLanes: OrderedSet<OverlayLane> = []

        var now: OverlayInstant { state.time }

        mutating func apply(_ event: OverlayEvent) {
            state.time = event.timestamp.map { max(now, $0) } ?? now
            switch event {
            case .submit(let request, _): submit(request)
            case .install(let id, let mountID, _) where state.mountID == mountID: install(id: id)
            case .didPresent(let id, let mountID, _) where state.mountID == mountID: didPresent(id: id)
            case .didRemove(let id, let mountID, _) where state.mountID == mountID: didRemove(id: id)
            case .requestDismiss(let id, let reason, let disablesAnimations, _): requestDismiss(id: id, reason: reason, disablesAnimations: disablesAnimations)
            case .interact(let id, let mountID, let reason, _) where state.mountID == mountID && state.acceptsInput:
                switch state.entry(id: id) {
                case let entry?
                where entry.request.backend == .inWindow && entry.isInstalled && entry.phase.isLive && entry.request.interaction.acceptsInput && entry.request.allowsInteractiveDismissal
                    && !state.isBlocked(id, by: state.currentModal?.id):
                    switch reason {
                    case .escape: escape(entry)
                    default: requestDismiss(id: id, reason: reason)
                    }
                default: break
                }
            case .requestDismissUnlessBeingReplaced(let id, _) where !state.isBeingReplaced(id): requestDismiss(id: id, reason: .programmatic)
            case .cancel(let id, let disablesAnimations, _): cancel(id: id, disablesAnimations: disablesAnimations)
            case .dismissAll(let lane, let disablesAnimations, _): dismissAll(in: lane, disablesAnimations: disablesAnimations)
            case .escapePressed(let mountID, _) where state.mountID == mountID && state.acceptsInput: escape(state.topInteractiveEntry)
            case .panelEscapePressed(let id, _): escape(state.entry(id: id).flatMap { entry in entry.request.backend == .inWindow ? nil : entry })
            case .disarmEscape(let id): setEscapeArmed(id: id, isArmed: false)
            case .closeVetoResolved(let id, let reason, let decision, _): resolveVeto(id: id, reason: reason, decision: decision)
            case .hoverChanged(let id, let isHovered, let mountID, _) where state.mountID == mountID: updateHover(id: id, isHovered: isHovered)
            case .panelExposure(let id, let exposure, _): updatePanelExposure(id: id, exposure: exposure)
            case .readingHeldChanged(let id, let isHeld, _): updateReadingHold(id: id, isHeld: isHeld)
            case .wakeupFired:
                state.lastScheduledWakeup = nil
                expireDeadlines()
            case .attach(let mountID, let active, let clickThrough, let activity, _) where state.mountID == nil && !state.isInvalidated:
                state.mountID = mountID
                state.activate(active)
                state.clickThrough = clickThrough
                state.renderActivity = activity ?? state.renderActivity
                refresh(remountingPanels: true)
                effects.append(.publishEvent(.attached(mountID: mountID)))
            case .setActive(let active, let clickThrough, let mountID, let activity, _)
            where !state.isInvalidated && state.mountID == mountID
                && (state.isPresentationActive != active || state.clickThrough != clickThrough || activity.map { $0 != state.renderActivity } == true):
                state.activate(active)
                state.clickThrough = clickThrough
                state.renderActivity = activity ?? state.renderActivity
                settleInactiveDepartures()
                refresh(remountingPanels: true)
            case .detach(let mountID, _) where state.mountID == mountID:
                state.mountID = nil
                state.activate(false)
                state.entriesWithSlots.forEach { slot, entry in
                    switch (entry.request.backend, entry.phase.isLive, entry.isInstalled) {
                    case (.inWindow, true, true): detach(entry, slot: slot)
                    case (.panel, true, _):
                        detach(entry, slot: slot)
                        effects.append(.dismissBackend(id: entry.id, animated: false))
                    case (.panel, false, _): effects.append(.dismissBackend(id: entry.id, animated: false))
                    default: break
                    }
                }
                settleInactiveDepartures(includingPanels: true)
                refresh()
                effects.append(.publishEvent(.detached(mountID: mountID)))
            case .setSuspended(let suspended, _) where state.isSuspended != suspended:
                state.isSuspended = suspended
                refresh(remountingPanels: !suspended)
            case .setRenderActivity(let activity, _) where state.renderActivity != activity:
                state.renderActivity = activity
                refresh(remountingPanels: !activity.isPaused)
            case .acquireLease(let id, let lane, let priority, _) where !state.isInvalidated:
                state.leases.updateOrAppend(OverlayLeaseRecord(id: id, lane: lane, priority: priority))
                state.orderedEntries.filter { entry in entry.request.lane == lane && entry.phase.isLive && entry.request.priority < priority }.forEach { entry in
                    depart(entry.id, reason: .replaced, disablesAnimations: false)
                }
                touchedLanes.append(lane)
                refresh()
                effects.append(.publishEvent(.leaseAcquired(id: id, lane: lane, priority: priority)))
            case .releaseLease(let id, _):
                switch state.leases.remove(id: id) {
                case let lease?:
                    touchedLanes.append(lease.lane)
                    refresh()
                    effects.append(.publishEvent(.leaseReleased(id: lease.id, lane: lease.lane)))
                case nil: break
                }
            case .invalidate where !state.isInvalidated:
                state.isInvalidated = true
                retireAll(reason: .invalidated)
                effects.append(.publishEvent(.invalidated))
            case .ownerReleased: retireAll(reason: .ownerReleased)
            case .install, .didPresent, .didRemove, .interact, .requestDismissUnlessBeingReplaced, .escapePressed, .hoverChanged, .attach, .setActive, .detach, .setSuspended, .setRenderActivity,
                .acquireLease, .invalidate:
                break
            }
        }

        // --- [SUBMISSION]

        private mutating func submit(_ submitted: OverlayRequestState) {
            let parent = submitted.parentID.flatMap(state.entry(id:))
            let duplicate = state.entry(id: submitted.id) != nil || state.waitingRequest(id: submitted.id) != nil
            switch (state.isInvalidated, duplicate, submitted.parentID, parent?.phase.isLive) {
            case (true, _, _, _): finish(submitted.id, reason: .invalidated)
            case (_, true, _, _): break
            case (_, _, .some, nil), (_, _, .some, false): finish(submitted.id, reason: .ownerReleased)
            case (false, false, _, _): enqueue(submitted)
            }
        }

        private mutating func enqueue(_ submitted: OverlayRequestState) {
            let route = submitted.route
            var queue = state.routes[route] ?? OverlayRouteState()
            let target = submitted.replacement?.targetID
            let queuedTarget = target.flatMap { queue.waiting[id: $0] }
            let liveTarget = target.flatMap { id in queue.slots.values.first { entries in entries.last?.id == id && entries.last?.phase.isLive == true }?.last }
            let previousReservation = liveTarget.flatMap { target in queue.waitingReplacement(of: target.id) }
            let debounceTarget =
                submitted.debounce > .zero ? queue.waiting.first { request in request.debounce > .zero && request.debounceKey == submitted.debounceKey && request.replacement == nil } : nil
            let displaced = queuedTarget ?? previousReservation ?? (liveTarget == nil ? debounceTarget : nil)
            switch (submitted.replacement, queuedTarget, liveTarget) {
            case (.required, nil, nil): finish(submitted.id, reason: .replacementUnavailable)
            default:
                var request = submitted
                request.replacement =
                    queuedTarget?.replacement.map { reservation in submitted.replacement?.retargeted(to: reservation.targetID) ?? reservation } ?? liveTarget.flatMap { _ in submitted.replacement }
                request.position = displaced?.position ?? liveTarget?.request.position ?? state.nextPosition
                let requestedDelay = max(submitted.delay, submitted.debounce)
                request.eligibleAt =
                    switch (displaced, submitted.debounce > .zero) {
                    case (.some(let prior), false): prior.eligibleAt
                    case (_, _): now.advanced(by: requestedDelay)
                    }
                switch (displaced, liveTarget) {
                case (let prior?, _):
                    queue.waiting.remove(id: prior.id)
                    finish(prior.id, reason: .replaced)
                case (nil, nil): state.nextPosition &+= 1
                case (nil, .some): break
                }
                queue.waiting.updateOrAppend(request)
                write(queue, at: route)
                refresh()
            }
        }

        // --- [PRESENTATION]

        private mutating func install(id: UUID) {
            switch (state.isPresentationActive, state.entry(id: id), state.location(of: id)) {
            case (let active, let entry?, let location?) where (active || entry.request.backend != .inWindow) && entry.phase.isLive && !entry.isInstalled:
                let backdrop = state.currentBackdropOwner?.id
                state.routes[location.route]?.slots[location.slotID]?[id: id]?.installation = .installed
                switch state.routes[location.route]?.slots[location.slotID]?.prefix(while: { item in item.id != id }).last(where: \.phase.isLive) {
                case let item?: depart(item.id, reason: .replaced, disablesAnimations: entry.entranceDisablesAnimations, holdsReplacedSlot: true)
                case nil: break
                }
                updateBackdrop(from: backdrop, disablesAnimations: entry.entranceDisablesAnimations)
                touchedLanes.append(location.route.lane)
                refresh()
            default: break
            }
        }

        private mutating func didPresent(id: UUID) {
            switch (state.isPresentationActive, state.entry(id: id), state.location(of: id)) {
            case (let active, var entry?, let location?) where (active || entry.request.backend != .inWindow) && entry.isInstalled && entry.needsEntranceCompletion:
                effects.append(.presented(id: id))
                switch entry.veto {
                case nil:
                    entry.phase = .presented
                    effects.append(.publishPhase(id: id, phase: .presented))
                case .some: entry.veto?.wasPresented = true
                }
                state.replace(entry, at: location)
                touchedLanes.append(location.route.lane)
                refresh()
            default: break
            }
        }

        private mutating func didRemove(id: UUID) {
            switch state.entry(id: id)?.phase[case: \.dismissing] {
            case let reason?:
                remove(id, reason: reason)
                refresh()
            case nil: break
            }
        }

        // --- [DISMISSAL]

        private mutating func requestDismiss(id: UUID, reason: OverlayCloseReason, disablesAnimations: Bool = false) {
            switch (state.route(waitingFor: id), state.entry(id: id), state.location(of: id)) {
            case (let route?, _, _):
                removeWaiter(id, route: route, reason: reason.endReason)
                refresh()
            case (_, var entry?, let location?) where entry.phase.isLive && (!reason.isInteractive || entry.request.allowsInteractiveDismissal):
                switch (reason.allowsVeto && entry.request.hasCloseVeto, entry.veto) {
                case (true, nil):
                    entry.veto = OverlaySlotEntry.Veto(wasPresented: entry.phase == .presented, disablesAnimations: disablesAnimations)
                    entry.phase = .awaitingCloseVeto(reason)
                    state.replace(entry, at: location)
                    effects.append(.publishPhase(id: id, phase: entry.phase))
                    effects.append(.evaluateCloseVeto(id: id, reason: reason))
                    touchedLanes.append(location.route.lane)
                case (true, .some): break
                case (false, _): depart(id, reason: reason.endReason, disablesAnimations: disablesAnimations, closeRequest: reason)
                }
                refresh()
            default: break
            }
        }

        private mutating func resolveVeto(id: UUID, reason: OverlayCloseReason, decision: OverlayCloseDecision) {
            let current = state.entry(id: id)
            switch (current, current?.veto, state.location(of: id)) {
            case (var entry?, let veto?, let location?) where entry.phase == .awaitingCloseVeto(reason):
                effects.append(.publishEvent(.vetoEvaluated(id: id, reason: reason, decision: decision)))
                switch decision {
                case .allow: depart(id, reason: reason.endReason, disablesAnimations: veto.disablesAnimations, closeRequest: reason)
                case .refuse:
                    entry.veto = nil
                    entry.phase = veto.wasPresented ? .presented : .presenting
                    state.replace(entry, at: location)
                    setEscapeArmed(id: id, isArmed: false)
                    switch entry.request.backend {
                    case .panel where entry.isInstalled: effects.append(.presentBackend(id: id, backend: entry.request.backend, placement: entry.request.placement))
                    case .panel, .inWindow: break
                    }
                    effects.append(.publishPhase(id: id, phase: entry.phase))
                    touchedLanes.append(location.route.lane)
                }
                refresh()
            default: break
            }
        }

        private mutating func cancel(id: UUID, disablesAnimations: Bool) {
            switch state.route(waitingFor: id) {
            case let route?: removeWaiter(id, route: route, reason: .dismissed)
            case nil: depart(id, reason: .dismissed, disablesAnimations: disablesAnimations)
            }
            refresh()
        }

        private mutating func dismissAll(in lane: OverlayLane?, disablesAnimations: Bool) {
            let routes = state.orderedRoutes.filter { route, _ in lane == nil || route.lane == lane }
            routes.forEach { route, queue in queue.waiting.ids.forEach { removeWaiter($0, route: route, reason: .dismissed) } }
            routes.flatMap { _, queue in queue.entries }.forEach { entry in
                switch (entry.phase, entry.request.backend) {
                case (.dismissing, .panel) where disablesAnimations: effects.append(.dismissBackend(id: entry.id, animated: false))
                case (let phase, _) where phase.isLive: depart(entry.id, reason: .dismissed, disablesAnimations: disablesAnimations)
                default: break
                }
            }
            refresh()
        }

        private mutating func depart(_ id: UUID, reason: OverlayEndReason, disablesAnimations: Bool, holdsReplacedSlot: Bool = false, closeRequest: OverlayCloseReason? = nil) {
            switch (state.entry(id: id), state.location(of: id)) {
            case (var entry?, let location?) where entry.phase.isLive:
                let route = location.route
                let backdrop = state.currentBackdropOwner?.id
                let descendants = state.orderedRoutes.filter { address, _ in address.parentID.map { owner in owner == id || state.ancestors(of: owner).contains(id) } ?? false }
                let descendantReason: OverlayEndReason = reason == .invalidated ? .invalidated : .ownerReleased
                descendants.reversed().forEach { route, queue in retire(route: route, queue: queue, reason: descendantReason) }
                settleReplacement(for: entry, route: route, slot: location.slotID)
                let occupied = state.routes[route].map { queue in queue.occupiedSlots(policy: queue.queue(fallback: fallback(for: route))) } ?? 0
                entry.phase = .dismissing(reason)
                entry.closeRequest = closeRequest
                entry.veto = nil
                entry.isReadingHeld = false
                entry.isHovered = false
                entry.timeout = nil
                entry.exitDisablesAnimations = disablesAnimations
                entry.holdsReplacedSlot = holdsReplacedSlot
                state.replace(entry, at: location)
                updateBackdrop(from: backdrop, disablesAnimations: disablesAnimations)
                setEscapeArmed(id: id, isArmed: false)
                effects.append(.publishPhase(id: id, phase: entry.phase))
                touchedLanes.append(route.lane)
                reserveRefill(for: entry, route: route, occupiedBefore: occupied, reason: reason)
                switch entry.request.backend {
                case .inWindow where state.isPresentationActive && entry.isInstalled: break
                case .inWindow: remove(id, reason: reason)
                case .panel where entry.isInstalled: effects.append(.dismissBackend(id: id, animated: !disablesAnimations))
                case .panel:
                    effects.append(.dismissBackend(id: id, animated: false))
                    remove(id, reason: reason)
                }
            default: break
            }
        }

        private mutating func remove(_ id: UUID, reason: OverlayEndReason) {
            switch (state.entry(id: id), state.location(of: id)) {
            case (let entry?, let location?):
                let backdrop = state.currentBackdropOwner?.id
                let route = location.route
                let occupied = state.routes[route].map { queue in queue.occupiedSlots(policy: queue.queue(fallback: fallback(for: route))) } ?? 0
                switch state.routes[route]?.slots[location.slotID]?.count {
                case 1: state.routes[route]?.slots[location.slotID] = nil
                default: state.routes[route]?.slots[location.slotID]?[id: id] = nil
                }
                reserveRefill(for: entry, route: route, occupiedBefore: occupied, reason: reason)
                prune(route)
                updateBackdrop(from: backdrop, disablesAnimations: entry.exitDisablesAnimations)
                finish(id, reason: reason)
                touchedLanes.append(route.lane)
            default: break
            }
        }

        private mutating func updateBackdrop(from predecessor: UUID?, disablesAnimations: Bool) {
            let current = state.currentBackdropOwner?.id
            state.backdropDisablesAnimations = predecessor == current ? state.backdropDisablesAnimations : disablesAnimations
        }

        private mutating func settleReplacement(for entry: OverlaySlotEntry, route: OverlayRoute, slot: UUID) {
            switch state.routes[route]?.waitingReplacement(of: entry.id) {
            case let successor?:
                switch successor.replacement {
                case .required: removeWaiter(successor.id, route: route, reason: .replacementUnavailable)
                case .preferred:
                    let predecessor = state.routes[route]?.slots[slot]?.prefix { item in item.id != entry.id }.last(where: \.phase.isLive)
                    state.routes[route]?.waiting[id: successor.id]?.replacement = predecessor.map { item in .preferred(item.id) }
                case nil: break
                }
            case nil: break
            }
        }

        private mutating func removeWaiter(_ id: UUID, route: OverlayRoute, reason: OverlayEndReason) {
            switch state.routes[route]?.waiting.remove(id: id) {
            case .some:
                finish(id, reason: reason)
                prune(route)
                touchedLanes.append(route.lane)
            case nil: break
            }
        }

        private mutating func detach(_ entry: OverlaySlotEntry, slot: UUID) {
            var detached = entry
            detached.installation = .detached
            detached.panelExposure = entry.panelExposure.map { _ in .hidden }
            state.replace(detached, at: (entry.request.route, slot))
            setEscapeArmed(id: entry.id, isArmed: false)
            touchedLanes.append(entry.request.lane)
        }

        private mutating func settleInactiveDepartures(includingPanels: Bool = false) {
            switch state.activationID {
            case nil:
                state.orderedEntries.filter { entry in includingPanels || entry.request.backend == .inWindow }.forEach { entry in
                    entry.phase[case: \.dismissing].map { reason in remove(entry.id, reason: reason) }
                }
            case .some: break
            }
        }

        private mutating func retireAll(reason: OverlayEndReason) {
            state.activate(false)
            touchedLanes.append(contentsOf: state.leases.map(\.lane))
            state.leases.removeAll()
            state.orderedRoutes.reversed().forEach { route, queue in retire(route: route, queue: queue, reason: reason) }
            state.backdropDisablesAnimations = true
        }

        private mutating func retire(route: OverlayRoute, queue: OverlayRouteState, reason: OverlayEndReason) {
            state.routes[route] = nil
            queue.waiting.sorted { lhs, rhs in lhs.position < rhs.position }.forEach { request in finish(request.id, reason: reason) }
            effects.append(contentsOf: queue.entries.lazy.filter(\.isEscapeArmed).map { .publishEscapeArmed(id: $0.id, isArmed: false) })
            queue.entries.forEach { entry in
                switch entry.request.backend {
                case .inWindow: break
                case .panel: effects.append(.dismissBackend(id: entry.id, animated: false))
                }
                finish(entry.id, reason: entry.phase[case: \.dismissing] ?? reason)
            }
            touchedLanes.append(route.lane)
        }

        private mutating func finish(_ id: UUID, reason: OverlayEndReason) {
            effects.append(.publishPhase(id: id, phase: .finished(reason)))
            effects.append(.resolveHandle(id: id, outcome: reason))
        }

        // --- [PROMOTION]

        private mutating func refresh(remountingPanels: Bool = false) {
            let remounts: [OverlayEffect] =
                remountingPanels && state.isEffectivelyActive
                ? state.orderedEntries.compactMap { entry in
                    entry.request.backend != .inWindow && entry.installation == .detached && entry.phase.isLive
                        ? .presentBackend(id: entry.id, backend: entry.request.backend, placement: entry.request.placement) : nil
                } : []
            effects.append(contentsOf: remounts)
            state.orderedRoutes.map(\.key).forEach { route in
                settleRefill(in: route)
                promote(route)
            }
            updateReadings()
        }

        private func fallback(for route: OverlayRoute) -> OverlayQueue { state.defaultQueue ?? route.lane.defaultQueue }

        private func canPromote(in route: OverlayRoute) -> Bool {
            state.isEffectivelyActive && (route.parentID.map { id in state.entry(id: id).map { parent in parent.isInstalled && parent.phase.isLive } ?? false } ?? true)
        }

        private mutating func promote(_ route: OverlayRoute) {
            switch state.routes[route] {
            case let queue? where canPromote(in: route):
                let policy = queue.queue(fallback: fallback(for: route))
                let leaseFloor = state.highestLeasePriority(in: route.lane)
                let candidates = queue.waiting.filter { request in request.eligibleAt <= now && (leaseFloor.map { request.priority >= $0 } ?? true) }.sorted { lhs, rhs in
                    lhs.isOrderedBefore(rhs, order: policy.displayOrder)
                }
                candidates.forEach { admit($0.id, route: route, policy: policy) }
            default: break
            }
        }

        private mutating func admit(_ id: UUID, route: OverlayRoute, policy: OverlayQueue) {
            switch (state.routes[route], state.routes[route]?.waiting[id: id]) {
            case (let queue?, let request?):
                let capacity = queue.occupiedSlots(policy: policy) < policy.capacity
                let weakest =
                    policy.preemptsLowerPriority && !capacity && queue.refill == nil && request.replacement == nil
                    ? queue.slots.compactMap { slot, entries in entries.last(where: \.phase.isLive).map { (id: slot, request: $0.request) } }.max { lhs, rhs in
                        lhs.request.isOrderedBefore(rhs.request, order: .priority)
                    } : nil
                switch (request.replacement, capacity, queue.refill, weakest) {
                case (.some(let replacement), _, _, _):
                    let target = queue.slots.first { _, entries in entries.last?.id == replacement.targetID && entries.last?.phase.isLive == true }
                    switch target {
                    case let slot?: add(request, route: route, slot: slot.key, predecessor: slot.value.last)
                    case nil: removeWaiter(request.id, route: route, reason: .replacementUnavailable)
                    }
                case (nil, true, nil, _):
                    add(request, route: route, slot: request.id, predecessor: nil)
                    let delay = max(request.refillDelay, state.defaultRefillDelay)
                    switch state.routes[route] {
                    case let updated? where delay > .zero && updated.hasOrdinaryWaiter && updated.occupiedSlots(policy: policy) < policy.capacity:
                        state.routes[route]?.refill = .running(until: state.time.advanced(by: delay))
                    default: break
                    }
                case (nil, false, nil, let victim?) where request.priority > victim.request.priority:
                    queue.slots[victim.id]?.filter(\.phase.isLive).forEach { depart($0.id, reason: .replaced, disablesAnimations: request.entranceDisablesAnimations) }
                    add(request, route: route, slot: victim.id, predecessor: nil)
                case (nil, _, _, _): break
                }
            default: break
            }
        }

        private mutating func add(_ request: OverlayRequestState, route: OverlayRoute, slot: UUID, predecessor: OverlaySlotEntry?) {
            state.routes[route]?.waiting.remove(id: request.id)
            state.routes[route]?.slots[slot, default: []].append(OverlaySlotEntry(request: request))
            effects.append(.publishPhase(id: request.id, phase: .presenting))
            touchedLanes.append(route.lane)
            switch predecessor {
            case let previous? where !previous.isInstalled: depart(previous.id, reason: .replaced, disablesAnimations: request.entranceDisablesAnimations, holdsReplacedSlot: true)
            default: break
            }
            switch request.backend {
            case .inWindow: break
            case .panel: effects.append(.presentBackend(id: request.id, backend: request.backend, placement: request.placement))
            }
        }

        private mutating func reserveRefill(for entry: OverlaySlotEntry, route: OverlayRoute, occupiedBefore: Int, reason: OverlayEndReason) {
            let delay = max(entry.request.refillDelay, state.defaultRefillDelay)
            switch state.routes[route] {
            case let queue? where queue.refill == nil && queue.hasOrdinaryWaiter && (reason != .replaced || entry.holdsReplacedSlot) && delay > .zero:
                let policy = queue.queue(fallback: entry.request.queue)
                switch (occupiedBefore >= policy.capacity, queue.occupiedSlots(policy: policy) < occupiedBefore) {
                case (true, true):
                    let refill = OverlayBudget.paused(delay).advancing(canPromote(in: route), now: now)
                    state.routes[route]?.refill = refill
                default: break
                }
            default: break
            }
        }

        private mutating func settleRefill(in route: OverlayRoute) {
            let refill = state.routes[route].flatMap { queue in
                queue.refill.flatMap { budget in queue.hasOrdinaryWaiter && budget.remaining(at: now) > .zero ? budget.advancing(canPromote(in: route), now: now) : nil }
            }
            state.routes[route]?.refill = refill
        }

        private mutating func write(_ queue: OverlayRouteState, at route: OverlayRoute) {
            state.routes[route] = queue.isEmpty ? nil : queue
            touchedLanes.append(route.lane)
        }

        private mutating func prune(_ route: OverlayRoute) {
            switch state.routes[route] {
            case let queue? where queue.isEmpty: state.routes[route] = nil
            case let queue? where !queue.hasOrdinaryWaiter: state.routes[route]?.refill = nil
            default: break
            }
        }

        // --- [INPUT]

        private mutating func escape(_ target: OverlaySlotEntry?) {
            switch target {
            case let entry? where entry.phase.isLive && entry.isInstalled && entry.request.interaction.acceptsInput && entry.request.allowsInteractiveDismissal:
                switch (entry.request.requiresTwoStageEscape, entry.isEscapeArmed, entry.veto) {
                case (_, _, .some): break
                case (true, false, nil):
                    setEscapeArmed(id: entry.id, isArmed: true)
                    effects.append(.announceEscapeArmed)
                case (_, _, nil): requestDismiss(id: entry.id, reason: .escape)
                }
            default: break
            }
        }

        mutating func setEscapeArmed(id: UUID, isArmed: Bool) {
            switch (state.entry(id: id), state.location(of: id)) {
            case (var entry?, let location?) where entry.isEscapeArmed != isArmed:
                entry.isEscapeArmed = isArmed
                state.replace(entry, at: location)
                effects.append(.publishEscapeArmed(id: id, isArmed: isArmed))
                touchedLanes.append(location.route.lane)
            default: break
            }
        }

        private mutating func updateHover(id: UUID, isHovered: Bool) {
            let current = state.entry(id: id)
            let hover =
                switch current.map({ state.exposure(of: $0, blockedBy: state.currentModal?.id) }) {
                case .visible(let acceptsInput, _): isHovered && acceptsInput
                case .hidden, nil: false
                }
            switch (current, state.location(of: id)) {
            case (var entry?, let location?) where entry.isInstalled && entry.phase.isLive && entry.isHovered != hover:
                entry.isHovered = hover
                state.replace(entry, at: location)
                touchedLanes.append(location.route.lane)
                updateReadings()
            default: break
            }
        }

        private mutating func updatePanelExposure(id: UUID, exposure: OverlayPanelExposure) {
            switch (state.entry(id: id), state.location(of: id)) {
            case (var entry?, let location?) where entry.phase.isLive && entry.request.backend != .inWindow && entry.panelExposure != exposure:
                entry.panelExposure = exposure
                state.replace(entry, at: location)
                switch exposure {
                case .hidden, .visible(false, _): setEscapeArmed(id: id, isArmed: false)
                case .visible(true, _): break
                }
                touchedLanes.append(location.route.lane)
                updateReadings()
            default: break
            }
        }

        private mutating func updateReadingHold(id: UUID, isHeld: Bool) {
            switch (state.entry(id: id), state.location(of: id)) {
            case (var entry?, let location?) where entry.phase.isLive && entry.timeout != nil && entry.isReadingHeld != isHeld:
                entry.isReadingHeld = isHeld
                state.replace(entry, at: location)
                touchedLanes.append(location.route.lane)
                updateReadings()
            default: break
            }
        }

        // --- [TIMING]

        private mutating func updateReadings() {
            let modal = state.currentModal?.id
            let previous = state
            let now = now
            previous.entriesWithSlots.lazy.filter(\.entry.phase.isLive).compactMap { slot, current -> (UUID, OverlaySlotEntry, AttributedString?)? in
                let access: (input: Bool, reading: Bool) =
                    switch previous.exposure(of: current, blockedBy: modal) {
                    case .hidden: (false, false)
                    case .visible(let acceptsInput, let activity):
                        (current.isInstalled && acceptsInput, current.isInstalled && !activity.isPaused && (acceptsInput || !current.request.interaction.acceptsInput))
                    }
                let readable = access.reading && !previous.isSuspended && current.phase == .presented
                var entry = current
                entry.isHovered = access.input && current.isHovered
                entry.timeout = current.timeout.map { budget in budget.advancing(readable && !entry.isHovered && !current.isReadingHeld, now: now) }
                let announcement = readable ? entry.pendingAnnouncement.take() : nil
                return entry == current ? nil : (slot, entry, announcement)
            }.forEach { slot, entry, announcement in
                state.replace(entry, at: (entry.request.route, slot))
                touchedLanes.append(entry.request.lane)
                switch announcement {
                case let announcement?: effects.append(.postAnnouncement(announcement))
                case nil: break
                }
            }
        }

        private mutating func expireDeadlines() {
            state.orderedEntries.filter { entry in entry.timeout?.deadline.map { $0 <= now } ?? false }.forEach { entry in depart(entry.id, reason: .timedOut, disablesAnimations: false) }
            refresh()
        }

        mutating func scheduleWakeup() -> [OverlayEffect] {
            let now = now
            let deadline = state.routes.compactMap { route, queue -> OverlayInstant? in
                let reading = queue.entries.lazy.compactMap { $0.timeout?.deadline }.min()
                let refill = queue.refill?.deadline
                let leaseFloor = state.highestLeasePriority(in: route.lane)
                let admission =
                    canPromote(in: route)
                    ? queue.waiting.lazy.compactMap { request -> OverlayInstant? in
                        let availableAt = request.replacement == nil ? refill.map { max($0, request.eligibleAt) } ?? request.eligibleAt : request.eligibleAt
                        return availableAt > now && request.priority >= (leaseFloor ?? .min) ? availableAt : nil
                    }.min() : nil
                return [reading, refill, admission].compacted().min()
            }.min()
            let previous = state.lastScheduledWakeup
            state.lastScheduledWakeup = deadline
            return previous == deadline ? [] : [.scheduleWakeup(at: deadline)]
        }
    }
}

extension OverlayRequestState { fileprivate var route: OverlayRoute { OverlayRoute(lane: lane, parentID: parentID) } }
