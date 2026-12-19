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

    fileprivate var acceptsInput: Bool {
        switch self {
        case .hidden: false
        case .visible(let acceptsInput, _): acceptsInput
        }
    }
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

    fileprivate var route: OverlayRoute { OverlayRoute(lane: lane, parentID: parentID) }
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

private struct OverlayRoute: Hashable, Sendable {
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

    fileprivate var acceptsDismissal: Bool { phase.isLive && isInstalled && request.interaction.acceptsInput && request.allowsInteractiveDismissal }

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
    var earliestPosition: UInt64 { chain(entries.lazy.map(\.request.position), waiting.lazy.map(\.position)).min() ?? .max }

    func policy(fallback: OverlayQueue) -> OverlayQueue { entries.first(where: \.phase.isLive)?.request.queue ?? slots.values.first?.first?.request.queue ?? waiting.first?.queue ?? fallback }

    func occupiedSlots(policy: OverlayQueue) -> Int {
        policy.waitsForDepartureFinish ? slots.count : slots.values.count { entries in entries.contains { entry in entry.phase.isLive || entry.holdsReplacedSlot } }
    }

    func entry(id: UUID) -> (slot: UUID, entry: OverlaySlotEntry)? { slots.firstNonNil { slot, entries in entries[id: id].map { (slot, $0) } } }

    func replacementTarget(id: UUID) -> (slot: UUID, entry: OverlaySlotEntry)? {
        slots.firstNonNil { slot, entries in entries.last.flatMap { entry in entry.id == id && entry.phase.isLive ? (slot, entry) : nil } }
    }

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
        let positioned = routes.map { (route: $0, position: $0.value.earliestPosition) }
        return positioned.sorted { lhs, rhs in (lhs.position, lhs.route.key.lane.rawValue) < (rhs.position, rhs.route.key.lane.rawValue) }.map(\.route)
    }

    fileprivate var canvasContext: (UUID?, UInt64?, Bool, RenderActivity, Bool, Bool) { (mountID, activationID, acceptsInput, renderActivity, isSuspended, isInvalidated) }

    fileprivate var canvasEntries: (modal: UUID?, backdropOwner: UUID?, backdropDisablesAnimations: Bool, topEntry: UUID?) {
        let modal = currentModal?.id
        return (modal, modal ?? frontmost(where: \.request.interaction.isModal)?.id, backdropDisablesAnimations, topInteractiveEntry(blockedBy: modal)?.id)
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

    public func entry(id: UUID) -> OverlaySlotEntry? { locatedEntry(id: id)?.entry }

    fileprivate func locatedEntry(id: UUID) -> (slot: UUID, entry: OverlaySlotEntry)? { routes.values.firstNonNil { $0.entry(id: id) } }

    public func waitingRequest(id: UUID) -> OverlayRequestState? { routes.values.firstNonNil { $0.waiting[id: id] } }

    fileprivate func route(waitingFor id: UUID) -> OverlayRoute? { routes.first { _, route in route.waiting[id: id] != nil }?.key }

    fileprivate func isBeingReplaced(_ id: UUID) -> Bool {
        locatedEntry(id: id).map { slot, entry in
            let queue = routes[entry.request.route]
            let successors = queue?.slots[slot]?.reversed().prefix { $0.id != id }
            return queue?.waitingReplacement(of: id) != nil || successors?.contains(where: \.phase.isLive) == true
        } ?? false
    }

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
        let before = state.canvasEntries
        var reduction = Reduction(state: state)
        reduction.apply(event)
        let after = reduction.state.canvasEntries
        switch before.topEntry {
        case let previous? where after.topEntry != previous || (state.acceptsInput && !reduction.state.acceptsInput): reduction.setEscapeArmed(id: previous, isArmed: false)
        default: break
        }
        let canvas = before == after && state.canvasContext == reduction.state.canvasContext ? [] : [OverlayEffect.publishCanvas]
        let bands = reduction.touchedLanes.isEmpty ? [] : changedBands(from: state.entriesWithSlots.map(\.entry), to: reduction.state.entriesWithSlots.map(\.entry))
        let wakeup = reduction.scheduleWakeup()
        state = reduction.state
        return reduction.effects + reduction.touchedLanes.map(OverlayEffect.publishLane) + bands + canvas + wakeup
    }

    private static func changedBands(from before: [OverlaySlotEntry], to after: [OverlaySlotEntry]) -> [OverlayEffect] {
        func inWindowBands(_ entries: [OverlaySlotEntry]) -> [OverlayBand: [OverlaySlotEntry]] {
            let inWindow = entries.filter { $0.request.backend == .inWindow }.sorted { lhs, rhs in lhs.request.position < rhs.request.position }
            return Dictionary(grouping: inWindow, by: \.request.band)
        }
        let previous = inWindowBands(before)
        let current = inWindowBands(after)
        return OverlayBand.allCases.compactMap { band in previous[band] == current[band] ? nil : .publishBand(band) }
    }

    private struct Reduction {
        var state: OverlayReducerState
        var effects: [OverlayEffect] = []
        var touchedLanes: OrderedSet<OverlayLane> = []

        var now: OverlayInstant { state.time }

        private mutating func update(_ entry: OverlaySlotEntry, in slot: UUID) {
            state.routes[entry.request.route]?.slots[slot]?[id: entry.id] = entry
            touchedLanes.append(entry.request.lane)
        }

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
                case let entry? where entry.request.backend == .inWindow && entry.acceptsDismissal && !state.isBlocked(id, by: state.currentModal?.id):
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
            case .panelEscapePressed(let id, _): escape(state.entry(id: id).flatMap { entry in entry.request.backend != .inWindow && entry.panelExposure?.acceptsInput != false ? entry : nil })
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
            let liveTarget = target.flatMap(queue.replacementTarget(id:))?.entry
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
                state.routes[route] = queue
                touchedLanes.append(route.lane)
                refresh()
            }
        }

        // --- [PRESENTATION]

        private mutating func install(id: UUID) {
            switch state.locatedEntry(id: id) {
            case (let slot, let entry)? where (state.isPresentationActive || entry.request.backend != .inWindow) && entry.phase.isLive && !entry.isInstalled:
                let backdrop = state.currentBackdropOwner?.id
                state.routes[entry.request.route]?.slots[slot]?[id: id]?.installation = .installed
                switch state.routes[entry.request.route]?.slots[slot]?.prefix(while: { $0.id != id }).last(where: \.phase.isLive) {
                case let item?: depart(item.id, reason: .replaced, disablesAnimations: entry.entranceDisablesAnimations, holdsReplacedSlot: true)
                case nil: break
                }
                updateBackdrop(from: backdrop, disablesAnimations: entry.entranceDisablesAnimations)
                touchedLanes.append(entry.request.lane)
                refresh()
            default: break
            }
        }

        private mutating func didPresent(id: UUID) {
            switch state.locatedEntry(id: id) {
            case (let slot, var entry)? where (state.isPresentationActive || entry.request.backend != .inWindow) && entry.isInstalled && entry.needsEntranceCompletion:
                effects.append(.presented(id: id))
                switch entry.veto {
                case nil:
                    entry.phase = .presented
                    effects.append(.publishPhase(id: id, phase: .presented))
                case .some: entry.veto?.wasPresented = true
                }
                update(entry, in: slot)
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
            switch (state.route(waitingFor: id), state.locatedEntry(id: id)) {
            case (let route?, _):
                removeWaiter(id, route: route, reason: reason.endReason)
                refresh()
            case (_, (let slot, var entry)?) where entry.phase.isLive && (!reason.isInteractive || entry.request.allowsInteractiveDismissal):
                switch (reason.allowsVeto && entry.request.hasCloseVeto, entry.veto) {
                case (true, nil):
                    entry.veto = OverlaySlotEntry.Veto(wasPresented: entry.phase == .presented, disablesAnimations: disablesAnimations)
                    entry.phase = .awaitingCloseVeto(reason)
                    update(entry, in: slot)
                    effects.append(.publishPhase(id: id, phase: entry.phase))
                    effects.append(.evaluateCloseVeto(id: id, reason: reason))
                case (true, .some): break
                case (false, _): depart(id, reason: reason.endReason, disablesAnimations: disablesAnimations, closeRequest: reason)
                }
                refresh()
            default: break
            }
        }

        private mutating func resolveVeto(id: UUID, reason: OverlayCloseReason, decision: OverlayCloseDecision) {
            let current = state.locatedEntry(id: id)
            switch (current, current?.entry.veto) {
            case ((let slot, var entry)?, let veto?) where entry.phase == .awaitingCloseVeto(reason):
                effects.append(.publishEvent(.vetoEvaluated(id: id, reason: reason, decision: decision)))
                switch decision {
                case .allow: depart(id, reason: reason.endReason, disablesAnimations: veto.disablesAnimations, closeRequest: reason)
                case .refuse:
                    entry.veto = nil
                    entry.phase = veto.wasPresented ? .presented : .presenting
                    update(entry, in: slot)
                    setEscapeArmed(id: id, isArmed: false)
                    presentPanel(for: entry.request, when: entry.isInstalled)
                    effects.append(.publishPhase(id: id, phase: entry.phase))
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
            switch state.locatedEntry(id: id) {
            case (let slot, var entry)? where entry.phase.isLive:
                let route = entry.request.route
                let backdrop = state.currentBackdropOwner?.id
                let descendants = state.orderedRoutes.filter { address, _ in address.parentID.map { owner in owner == id || state.ancestors(of: owner).contains(id) } ?? false }
                let descendantReason: OverlayEndReason = reason == .invalidated ? .invalidated : .ownerReleased
                descendants.reversed().forEach { route, queue in retire(route: route, queue: queue, reason: descendantReason) }
                settleReplacement(for: entry, slot: slot)
                let occupied = occupiedSlots(in: route)
                entry.phase = .dismissing(reason)
                entry.closeRequest = closeRequest
                entry.veto = nil
                entry.isReadingHeld = false
                entry.isHovered = false
                entry.timeout = nil
                entry.exitDisablesAnimations = disablesAnimations
                entry.holdsReplacedSlot = holdsReplacedSlot
                update(entry, in: slot)
                updateBackdrop(from: backdrop, disablesAnimations: disablesAnimations)
                setEscapeArmed(id: id, isArmed: false)
                effects.append(.publishPhase(id: id, phase: entry.phase))
                reserveRefill(for: entry, occupiedBefore: occupied, reason: reason)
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
            switch state.locatedEntry(id: id) {
            case (let slot, let entry)?:
                let backdrop = state.currentBackdropOwner?.id
                let route = entry.request.route
                let occupied = occupiedSlots(in: route)
                switch state.routes[route]?.slots[slot]?.count {
                case 1: state.routes[route]?.slots[slot] = nil
                default: state.routes[route]?.slots[slot]?[id: id] = nil
                }
                reserveRefill(for: entry, occupiedBefore: occupied, reason: reason)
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

        private mutating func settleReplacement(for entry: OverlaySlotEntry, slot: UUID) {
            let route = entry.request.route
            let successor = state.routes[route]?.waitingReplacement(of: entry.id)
            switch (successor, successor?.replacement) {
            case (let successor?, .required): removeWaiter(successor.id, route: route, reason: .replacementUnavailable)
            case (let successor?, .preferred):
                let predecessor = state.routes[route]?.slots[slot]?.prefix { $0.id != entry.id }.last(where: \.phase.isLive)
                state.routes[route]?.waiting[id: successor.id]?.replacement = predecessor.map { .preferred($0.id) }
            default: break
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
            update(detached, in: slot)
            setEscapeArmed(id: entry.id, isArmed: false)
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
            let remounts = remountingPanels && state.isEffectivelyActive ? state.orderedEntries.filter { $0.installation == .detached && $0.phase.isLive } : []
            remounts.forEach { presentPanel(for: $0.request) }
            state.orderedRoutes.map(\.key).forEach { advance($0) }
            updateReadings()
        }

        private func fallback(for route: OverlayRoute) -> OverlayQueue { state.defaultQueue ?? route.lane.defaultQueue }

        private func occupiedSlots(in route: OverlayRoute) -> Int { state.routes[route].map { $0.occupiedSlots(policy: $0.policy(fallback: fallback(for: route))) } ?? 0 }

        private mutating func presentPanel(for request: OverlayRequestState, when eligible: Bool = true) {
            switch request.backend {
            case .panel where eligible: effects.append(.presentBackend(id: request.id, backend: request.backend, placement: request.placement))
            case .panel, .inWindow: break
            }
        }

        private func canPromote(in route: OverlayRoute) -> Bool {
            state.isEffectivelyActive && (route.parentID.map { id in state.entry(id: id).map { parent in parent.isInstalled && parent.phase.isLive } ?? false } ?? true)
        }

        private mutating func advance(_ route: OverlayRoute) {
            switch state.routes[route] {
            case let queue?:
                let eligible = canPromote(in: route)
                let refill = queue.refill.flatMap { budget in queue.hasOrdinaryWaiter && budget.remaining(at: now) > .zero ? budget.advancing(eligible, now: now) : nil }
                state.routes[route]?.refill = refill
                switch (eligible, queue.waiting.isEmpty) {
                case (true, false):
                    let leaseFloor = state.highestLeasePriority(in: route.lane) ?? .min
                    let policy = queue.policy(fallback: fallback(for: route))
                    let ready = queue.waiting.filter { $0.eligibleAt <= now && $0.priority >= leaseFloor }
                    ready.sorted { lhs, rhs in lhs.isOrderedBefore(rhs, order: policy.displayOrder) }.forEach { admit($0.id, route: route, policy: policy) }
                case (false, _), (_, true): break
                }
            case nil: break
            }
        }

        private mutating func admit(_ id: UUID, route: OverlayRoute, policy: OverlayQueue) {
            let current = state.routes[route]
            switch (current, current?.waiting[id: id]) {
            case (let queue?, let request?):
                let capacity = queue.occupiedSlots(policy: policy) < policy.capacity
                let weakest =
                    policy.preemptsLowerPriority && !capacity && queue.refill == nil && request.replacement == nil
                    ? queue.slots.compactMap { slot, entries in entries.last(where: \.phase.isLive).map { (id: slot, request: $0.request) } }.max { lhs, rhs in
                        lhs.request.isOrderedBefore(rhs.request, order: .priority)
                    } : nil
                switch (request.replacement, capacity, queue.refill, weakest) {
                case (.some(let replacement), _, _, _):
                    switch queue.replacementTarget(id: replacement.targetID) {
                    case (let slot, let predecessor)?: add(request, slot: slot, predecessor: predecessor)
                    case nil: removeWaiter(request.id, route: route, reason: .replacementUnavailable)
                    }
                case (nil, true, nil, _):
                    add(request, slot: request.id)
                    let delay = max(request.refillDelay, state.defaultRefillDelay)
                    switch state.routes[route] {
                    case let updated? where delay > .zero && updated.hasOrdinaryWaiter && updated.occupiedSlots(policy: policy) < policy.capacity:
                        state.routes[route]?.refill = .running(until: state.time.advanced(by: delay))
                    default: break
                    }
                case (nil, false, nil, let victim?) where request.priority > victim.request.priority:
                    queue.slots[victim.id]?.filter(\.phase.isLive).forEach { depart($0.id, reason: .replaced, disablesAnimations: request.entranceDisablesAnimations) }
                    add(request, slot: victim.id)
                case (nil, _, _, _): break
                }
            default: break
            }
        }

        private mutating func add(_ request: OverlayRequestState, slot: UUID, predecessor: OverlaySlotEntry? = nil) {
            let route = request.route
            state.routes[route]?.waiting.remove(id: request.id)
            state.routes[route]?.slots[slot, default: []].append(OverlaySlotEntry(request: request))
            effects.append(.publishPhase(id: request.id, phase: .presenting))
            touchedLanes.append(route.lane)
            switch predecessor {
            case let previous? where !previous.isInstalled: depart(previous.id, reason: .replaced, disablesAnimations: request.entranceDisablesAnimations, holdsReplacedSlot: true)
            default: break
            }
            presentPanel(for: request)
        }

        private mutating func reserveRefill(for entry: OverlaySlotEntry, occupiedBefore: Int, reason: OverlayEndReason) {
            let route = entry.request.route
            let delay = max(entry.request.refillDelay, state.defaultRefillDelay)
            switch state.routes[route] {
            case let queue? where queue.refill == nil && queue.hasOrdinaryWaiter && (reason != .replaced || entry.holdsReplacedSlot) && delay > .zero:
                let policy = queue.policy(fallback: entry.request.queue)
                switch occupiedBefore {
                case policy.capacity... where queue.occupiedSlots(policy: policy) < occupiedBefore:
                    let refill = OverlayBudget.paused(delay).advancing(canPromote(in: route), now: now)
                    state.routes[route]?.refill = refill
                default: break
                }
            default: break
            }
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
            case let entry? where entry.acceptsDismissal:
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
            switch state.locatedEntry(id: id) {
            case (let slot, var entry)? where entry.isEscapeArmed != isArmed:
                entry.isEscapeArmed = isArmed
                update(entry, in: slot)
                effects.append(.publishEscapeArmed(id: id, isArmed: isArmed))
            default: break
            }
        }

        private mutating func updateHover(id: UUID, isHovered: Bool) {
            let current = state.locatedEntry(id: id)
            let hover = isHovered && current.map { state.exposure(of: $0.entry, blockedBy: state.currentModal?.id).acceptsInput } == true
            switch current {
            case (let slot, var entry)? where entry.isInstalled && entry.phase.isLive && entry.isHovered != hover:
                entry.isHovered = hover
                update(entry, in: slot)
                updateReadings()
            default: break
            }
        }

        private mutating func updatePanelExposure(id: UUID, exposure: OverlayPanelExposure) {
            switch state.locatedEntry(id: id) {
            case (let slot, var entry)? where entry.phase.isLive && entry.request.backend != .inWindow && entry.panelExposure != exposure:
                entry.panelExposure = exposure
                update(entry, in: slot)
                switch exposure {
                case .hidden, .visible(false, _): setEscapeArmed(id: id, isArmed: false)
                case .visible(true, _): break
                }
                updateReadings()
            default: break
            }
        }

        private mutating func updateReadingHold(id: UUID, isHeld: Bool) {
            switch state.locatedEntry(id: id) {
            case (let slot, var entry)? where entry.phase.isLive && entry.timeout != nil && entry.isReadingHeld != isHeld:
                entry.isReadingHeld = isHeld
                update(entry, in: slot)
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
                update(entry, in: slot)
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
                let leaseFloor = state.highestLeasePriority(in: route.lane) ?? .min
                let admission =
                    canPromote(in: route)
                    ? queue.waiting.lazy.compactMap { request -> OverlayInstant? in
                        let availableAt = request.replacement == nil ? refill.map { max($0, request.eligibleAt) } ?? request.eligibleAt : request.eligibleAt
                        return availableAt > now && request.priority >= leaseFloor ? availableAt : nil
                    }.min() : nil
                return [reading, refill, admission].compacted().min()
            }.min()
            let previous = state.lastScheduledWakeup
            state.lastScheduledWakeup = deadline
            return previous == deadline ? [] : [.scheduleWakeup(at: deadline)]
        }
    }
}
