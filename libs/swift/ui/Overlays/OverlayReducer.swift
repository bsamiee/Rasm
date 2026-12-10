import CasePaths
public import Foundation
public import Motion
public import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public enum OverlayInstallation: Equatable, Hashable, Sendable {
    case pending
    case installed
    case detached
}

public enum OverlayRefreshResult: Equatable, Sendable {
    case current(disablesAnimations: Bool)
    case deferred
    case withdrawn
}

public enum OverlayEvent: Equatable, Sendable {
    case submit(OverlayRequestState, now: OverlayInstant)
    case refreshResolved(id: UUID, result: OverlayRefreshResult, now: OverlayInstant)
    case sourceChanged(id: UUID, now: OverlayInstant)
    case install(id: UUID, mountID: UUID, now: OverlayInstant)
    case didPresent(id: UUID, mountID: UUID, now: OverlayInstant)
    case didRemove(id: UUID, mountID: UUID, now: OverlayInstant)
    case requestDismiss(id: UUID, reason: OverlayCloseReason, disablesAnimations: Bool, now: OverlayInstant)
    case requestDismissUnlessBeingReplaced(id: UUID, now: OverlayInstant)
    case dismissAll(lane: OverlayLane?, now: OverlayInstant)
    case escapePressed(mountID: UUID, now: OverlayInstant)
    case disarmEscape(id: UUID)
    case closeVetoResolved(id: UUID, reason: OverlayCloseReason, decision: OverlayCloseDecision, now: OverlayInstant)
    case hoverChanged(id: UUID, isHovered: Bool, mountID: UUID, now: OverlayInstant)
    case readingHeldChanged(id: UUID, isHeld: Bool, now: OverlayInstant)
    case wakeupFired(now: OverlayInstant)
    case attach(mountID: UUID, isActive: Bool, clickThrough: Bool, now: OverlayInstant)
    case setActive(isActive: Bool, clickThrough: Bool, mountID: UUID, now: OverlayInstant)
    case detach(mountID: UUID, now: OverlayInstant)
    case setSuspended(Bool, now: OverlayInstant)
    case setRenderActivity(RenderActivity, now: OverlayInstant)
    case acquireLease(id: UUID, lane: OverlayLane, priority: Int, now: OverlayInstant)
    case releaseLease(id: UUID, now: OverlayInstant)
    case invalidate(now: OverlayInstant)
    case ownerReleased(now: OverlayInstant)

    var timestamp: OverlayInstant? {
        switch self {
            case .submit(_, let now),
                .refreshResolved(_, _, let now),
                .sourceChanged(_, let now),
                .install(_, _, let now),
                .didPresent(_, _, let now),
                .didRemove(_, _, let now),
                .requestDismiss(_, _, _, let now),
                .requestDismissUnlessBeingReplaced(_, let now),
                .dismissAll(_, let now),
                .escapePressed(_, let now),
                .closeVetoResolved(_, _, _, let now),
                .hoverChanged(_, _, _, let now),
                .readingHeldChanged(_, _, let now),
                .wakeupFired(let now),
                .attach(_, _, _, let now),
                .setActive(_, _, _, let now),
                .detach(_, let now),
                .setSuspended(_, let now),
                .setRenderActivity(_, let now),
                .acquireLease(_, _, _, let now),
                .releaseLease(_, let now),
                .invalidate(let now),
                .ownerReleased(let now):
                now
            case .disarmEscape:
                nil
        }
    }
}

public enum OverlayEffect: Equatable, Sendable {
    case resolveHandle(id: UUID, outcome: OverlayEndReason)
    case publishPhase(id: UUID, phase: OverlayLifecyclePhase)
    case publishLane(OverlayLane)
    case publishCanvas
    case refreshSource(id: UUID, installation: OverlayInstallation)
    case presentBackend(id: UUID, backend: OverlayBackend, placement: OverlayPlacement)
    case dismissBackend(id: UUID, animated: Bool)
    case postAnnouncement(AttributedString)
    case announceEscapeArmed
    case scheduleWakeup(at: OverlayInstant?)
    case evaluateCloseVeto(id: UUID, reason: OverlayCloseReason)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct OverlayRequestState: Equatable, Sendable {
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
    public let hasRefreshSource: Bool

    public init(
        id: UUID,
        lane: OverlayLane,
        band: OverlayBand,
        backend: OverlayBackend,
        placement: OverlayPlacement,
        priority: Int,
        queue: OverlayQueue,
        interaction: OverlayInteraction,
        position: UInt64 = 0,
        eligibleAt: OverlayInstant = OverlayInstant(),
        delay: Duration = .zero,
        debounceKey: String? = nil,
        debounce: Duration = .zero,
        refillDelay: Duration = .zero,
        timeout: Duration? = nil,
        allowsInteractiveDismissal: Bool = true,
        requiresTwoStageEscape: Bool = false,
        hasCloseVeto: Bool = false,
        announcement: AttributedString? = nil,
        replacement: OverlayReplacementMode? = nil,
        hasRefreshSource: Bool = false,
    ) {
        self.id = id
        self.lane = lane
        self.band = band
        self.backend = backend
        self.placement = placement
        self.priority = priority
        self.position = position
        self.eligibleAt = eligibleAt
        self.delay = delay
        self.debounceKey = debounceKey
        self.debounce = debounce
        self.queue = queue
        self.refillDelay = refillDelay
        self.timeout = timeout
        self.interaction = interaction
        self.allowsInteractiveDismissal = allowsInteractiveDismissal
        self.requiresTwoStageEscape = requiresTwoStageEscape
        self.hasCloseVeto = hasCloseVeto
        self.announcement = announcement
        self.replacement = replacement
        self.hasRefreshSource = hasRefreshSource
    }

    public func isOrderedBefore(_ other: Self, order: OverlayDisplayOrder) -> Bool {
        switch order {
            case .fifo: position < other.position
            case .lifo: position > other.position
            case .priority: priority == other.priority ? position < other.position : priority > other.priority
        }
    }
}

public struct OverlaySlotEntry: Equatable, Sendable {
    public var request: OverlayRequestState
    public var phase: OverlayLifecyclePhase
    public var installation: OverlayInstallation
    public var isHovered = false
    public var isReadingHeld = false
    public var isEscapeArmed = false
    public var isRefreshDeferred = false
    public var refreshRevision: UInt64?
    public var remainingTimeout: Duration?
    public var timeoutDeadline: OverlayInstant?
    public var entranceDisablesAnimations = false
    public var exitDisablesAnimations = false
    public var pendingAnnouncement: AttributedString?

    public var id: UUID { request.id }
    public var isInstalled: Bool { installation == .installed }

    public init(request: OverlayRequestState, phase: OverlayLifecyclePhase = .presenting) {
        self.request = request
        self.phase = phase
        self.installation = request.backend == .inWindow ? .pending : .installed
        self.remainingTimeout = request.timeout
        self.pendingAnnouncement = request.announcement
    }
}

public struct OverlayLeaseRecord: Equatable, Hashable, Sendable {
    public let id: UUID
    public let lane: OverlayLane
    public let priority: Int
}

public struct OverlayLaneState: Equatable, Sendable {
    public var slots: OrderedDictionary<UUID, [OverlaySlotEntry]> = [:]
    public var waiting: OrderedDictionary<UUID, OverlayRequestState> = [:]
    public var replacements: [UUID: UUID] = [:]
    public var refillUntil: OverlayInstant?

    public init() {}

    public func activeQueuePolicy(fallback: OverlayQueue) -> OverlayQueue {
        slots.values.joined().first?.request.queue
            ?? waiting.values.first?.queue
            ?? fallback
    }

    public func occupiedSlotCount(policy: OverlayQueue) -> Int {
        policy.waitsForDepartureFinish
            ? slots.count
            : slots.values.count { entries in entries.contains(where: \.phase.isLive) }
    }

    public var isEmpty: Bool {
        slots.isEmpty && waiting.isEmpty && refillUntil == nil
    }

    fileprivate func slotLocation(for id: UUID) -> (slotID: UUID, index: Int)? {
        slots.lazy.compactMap { slotID, entries -> (slotID: UUID, index: Int)? in
            entries.firstIndex { entry in entry.id == id }.map { index in (slotID, index) }
        }.first
    }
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
        let backdropOwnerID: UUID?
        let backdropDisablesAnimations: Bool
        let modalID: UUID?
        let topEntryID: UUID?
        let inWindowIDs: [UUID]
    }

    public var defaultQueue: OverlayQueue?
    public var defaultRefillDelay: Duration
    public var mountID: UUID?
    public var activationID: UInt64?
    public var clickThrough = false
    public var isSuspended = false
    public var renderActivity: RenderActivity = .active
    public var isInvalidated = false
    public var nextPosition: UInt64 = 0
    public var nextRevision: UInt64 = 0
    public var nextActivation: UInt64 = 0
    public var lanes: [OverlayLane: OverlayLaneState] = [:]
    public var leases: OrderedDictionary<UUID, OverlayLeaseRecord> = [:]
    public var backdropDisablesAnimations = false
    public var lastScheduledWakeup: OverlayInstant?

    public init(defaultQueue: OverlayQueue? = nil, defaultRefillDelay: Duration = .zero) {
        self.defaultQueue = defaultQueue
        self.defaultRefillDelay = max(.zero, defaultRefillDelay)
    }

    public var isPresentationActive: Bool {
        activationID != nil
    }

    public var acceptsInput: Bool {
        isPresentationActive && !clickThrough
    }

    public var isEffectivelyActive: Bool {
        isPresentationActive && !isSuspended && !renderActivity.isPaused
    }

    public var currentModal: OverlaySlotEntry? {
        orderedEntries
            .reversed()
            .first { entry in
                entry.request.backend == .inWindow
                    && entry.isInstalled
                    && entry.phase.isLive
                    && entry.request.interaction.isModal
            }
    }

    public var currentBackdropOwner: OverlaySlotEntry? {
        currentModal
            ?? orderedEntries
            .reversed()
            .first { entry in
                entry.request.backend == .inWindow
                    && entry.isInstalled
                    && entry.request.interaction.isModal
            }
    }

    public var topInteractiveEntry: OverlaySlotEntry? {
        currentModal
            ?? orderedEntries
            .reversed()
            .first { entry in
                entry.phase.isLive
                    && entry.isInstalled
                    && entry.request.interaction.acceptsInput
            }
    }

    public var orderedEntries: [OverlaySlotEntry] {
        lanes.values
            .flatMap { lane in lane.slots.values.joined() }
            .sorted { lhs, rhs in
                (lhs.request.band, lhs.request.position) < (rhs.request.band, rhs.request.position)
            }
    }

    fileprivate var canvasProjection: CanvasProjection {
        CanvasProjection(
            mountID: mountID,
            activationID: activationID,
            acceptsInput: acceptsInput,
            renderActivity: renderActivity,
            backdropOwnerID: currentBackdropOwner?.id,
            backdropDisablesAnimations: backdropDisablesAnimations,
            modalID: currentModal?.id,
            topEntryID: topInteractiveEntry?.id,
            inWindowIDs:
                orderedEntries
                .filter { entry in entry.request.backend == .inWindow }
                .map(\.id),
        )
    }

    public func highestLeasePriority(in lane: OverlayLane) -> Int? {
        leases.values
            .lazy
            .filter { lease in lease.lane == lane }
            .map(\.priority)
            .max()
    }

    public func laneSnapshot(for lane: OverlayLane) -> OverlaySnapshot.LaneSnapshot {
        let state = lanes[lane] ?? OverlayLaneState()
        let active = state.slots.values.joined().map { entry in
            OverlaySnapshot.EntrySnapshot(
                id: entry.id,
                lane: lane,
                band: entry.request.band,
                phase: entry.phase,
                priority: entry.request.priority,
                isEscapeArmed: entry.isEscapeArmed,
                isHovered: entry.isHovered,
                isReadingHeld: entry.isReadingHeld,
                remainingTimeout: entry.remainingTimeout,
            )
        }
        return OverlaySnapshot.LaneSnapshot(
            active: active,
            queued: Array(state.waiting.keys),
            leases: leases.values.filter { lease in lease.lane == lane },
        )
    }

    public func snapshot() -> OverlaySnapshot {
        let activeLanes = Set(lanes.keys).union(leases.values.map(\.lane))
        let mapped = Dictionary(
            uniqueKeysWithValues: activeLanes.map { lane in
                (lane, laneSnapshot(for: lane))
            }
        )
        return OverlaySnapshot(
            mountID: mountID,
            activationID: activationID,
            isWindowActive: acceptsInput,
            clickThrough: clickThrough,
            isSuspended: isSuspended,
            renderActivity: renderActivity,
            isInvalidated: isInvalidated,
            lanes: mapped,
        )
    }

    public func entry(id: UUID) -> OverlaySlotEntry? {
        slotLocation(for: id).flatMap { location in
            lanes[location.lane]?.slots[location.slotID]?[location.index]
        }
    }

    public func waitingRequest(id: UUID) -> OverlayRequestState? {
        laneContainingWaiting(id).flatMap { lane in lanes[lane]?.waiting[id] }
    }

    fileprivate mutating func allocateActivationID() -> UInt64 {
        nextActivation &+= 1
        return nextActivation
    }

    fileprivate func laneContainingWaiting(_ id: UUID) -> OverlayLane? {
        lanes.first { pair in pair.value.waiting[id] != nil }?.key
    }

    fileprivate func slotLocation(for id: UUID) -> (lane: OverlayLane, slotID: UUID, index: Int)? {
        lanes.lazy.compactMap { lane, laneState -> (lane: OverlayLane, slotID: UUID, index: Int)? in
            laneState.slotLocation(for: id).map { match in (lane, match.slotID, match.index) }
        }.first
    }

    @discardableResult
    fileprivate mutating func modifyEntry(
        id: UUID,
        _ mutate: (OverlayLane, UUID, Int, [OverlaySlotEntry], inout OverlaySlotEntry) -> Bool,
    ) -> OverlayLane? {
        guard let location = slotLocation(for: id),
            let slotEntries = lanes[location.lane]?.slots[location.slotID]
        else { return nil }
        var entry = slotEntries[location.index]
        guard mutate(location.lane, location.slotID, location.index, slotEntries, &entry) else { return nil }
        lanes[location.lane]?.slots[location.slotID]?[location.index] = entry
        return location.lane
    }

    fileprivate mutating func forEachEntry(_ mutate: (OverlayLane, inout OverlaySlotEntry) -> Void) {
        for lane in Array(lanes.keys) {
            guard var laneState = lanes[lane] else { continue }
            for slotID in Array(laneState.slots.keys) {
                guard var entries = laneState.slots[slotID] else { continue }
                for index in entries.indices {
                    mutate(lane, &entries[index])
                }
                laneState.slots[slotID] = entries
            }
            lanes[lane] = laneState
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum OverlayReducer: Sendable {
    // --- [REDUCTION]

    public static func reduce(_ state: inout OverlayReducerState, event: OverlayEvent) -> [OverlayEffect] {
        let beforeProjection = state.canvasProjection
        var reduction = Reduction(state: state)
        reduction.apply(event)
        if reduction.state.canvasProjection != beforeProjection {
            reduction.emitCanvas()
        }
        if let now = event.timestamp {
            let deadline = reduction.nextWakeupDeadline(now: now)
            if reduction.state.lastScheduledWakeup != deadline {
                reduction.state.lastScheduledWakeup = deadline
                reduction.effects.append(.scheduleWakeup(at: deadline))
            }
        }
        state = reduction.state
        return reduction.effects
    }

    // --- [DISPATCH]

    private struct Reduction {
        var state: OverlayReducerState
        var effects: [OverlayEffect] = []
        var touchedLanes: Set<OverlayLane> = []
        var canvasDirty = false

        mutating func markLane(_ lane: OverlayLane) {
            if touchedLanes.insert(lane).inserted {
                effects.append(.publishLane(lane))
            }
        }

        mutating func emitCanvas() {
            guard !canvasDirty else { return }
            canvasDirty = true
            effects.append(.publishCanvas)
        }

        mutating func apply(_ event: OverlayEvent) {
            switch event {
                case .submit(let request, let now):
                    submit(request, now: now)
                case .refreshResolved(let id, let result, let now):
                    refreshResolved(id: id, result: result, now: now)
                case .sourceChanged(let id, let now):
                    sourceChanged(id: id, now: now)
                case .install(let id, let mountID, let now):
                    install(id: id, mountID: mountID, now: now)
                case .didPresent(let id, let mountID, let now):
                    didPresent(id: id, mountID: mountID, now: now)
                case .didRemove(let id, let mountID, let now):
                    didRemove(id: id, mountID: mountID, now: now)
                case .requestDismiss(let id, let reason, let disablesAnimations, let now):
                    requestDismiss(id: id, reason: reason, disablesAnimations: disablesAnimations, now: now)
                case .requestDismissUnlessBeingReplaced(let id, let now):
                    dismissUnlessBeingReplaced(id: id, now: now)
                case .dismissAll(let lane, let now):
                    dismissAll(lane: lane, now: now)
                case .escapePressed(let mountID, let now):
                    escapePressed(mountID: mountID, now: now)
                case .disarmEscape(let id):
                    disarmEscape(id: id)
                case .closeVetoResolved(let id, let reason, let decision, let now):
                    closeVetoResolved(id: id, reason: reason, decision: decision, now: now)
                case .hoverChanged(let id, let isHovered, let mountID, let now):
                    hoverChanged(id: id, isHovered: isHovered, mountID: mountID, now: now)
                case .readingHeldChanged(let id, let isHeld, let now):
                    readingHeldChanged(id: id, isHeld: isHeld, now: now)
                case .wakeupFired(let now):
                    handleWakeup(now: now)
                case .attach(let mountID, let isActive, let clickThrough, let now):
                    attach(mountID: mountID, isActive: isActive, clickThrough: clickThrough, now: now)
                case .setActive(let isActive, let clickThrough, let mountID, let now):
                    setActive(isActive: isActive, clickThrough: clickThrough, mountID: mountID, now: now)
                case .detach(let mountID, let now):
                    detach(mountID: mountID, now: now)
                case .setSuspended(let suspended, let now):
                    guard state.isSuspended != suspended else { return }
                    state.isSuspended = suspended
                    refreshAllLanes(now: now)
                case .setRenderActivity(let activity, let now):
                    guard state.renderActivity != activity else { return }
                    state.renderActivity = activity
                    refreshAllLanes(now: now)
                case .acquireLease(let id, let lane, let priority, let now):
                    state.leases[id] = OverlayLeaseRecord(id: id, lane: lane, priority: priority)
                    preemptLowerPriorityForLease(lane: lane, priority: priority, now: now)
                    markLane(lane)
                case .releaseLease(let id, let now):
                    guard let lease = state.leases.removeValue(forKey: id) else { return }
                    admitLane(lease.lane, now: now)
                    markLane(lease.lane)
                case .invalidate(let now):
                    guard !state.isInvalidated else { return }
                    state.isInvalidated = true
                    retireAll(reason: .invalidated, now: now)
                case .ownerReleased(let now):
                    retireAll(reason: .ownerReleased, now: now)
            }
        }

        // --- [SUBMISSION]

        private mutating func submit(_ rawRequest: OverlayRequestState, now: OverlayInstant) {
            if state.isInvalidated {
                effects.append(.resolveHandle(id: rawRequest.id, outcome: .invalidated))
                return
            }
            if case .required(let targetID)? = rawRequest.replacement, !canReplace(targetID) {
                effects.append(.resolveHandle(id: rawRequest.id, outcome: .replacementUnavailable))
                return
            }

            let lane = rawRequest.lane
            var laneState = state.lanes[lane] ?? OverlayLaneState()
            let applicable: OverlayReplacementMode? = rawRequest.replacement.flatMap { mode in canReplace(mode.targetID) ? mode : nil }
            let supersededReplacement: OverlayRequestState? =
                applicable
                .flatMap { mode in laneState.replacements[mode.targetID] }
                .flatMap { waitingID in laneState.waiting[waitingID] }
            let debouncedTarget =
                rawRequest.debounce > .zero
                ? laneState.waiting.values.first { candidate in
                    candidate.debounce > .zero && candidate.debounceKey == rawRequest.debounceKey
                }
                : nil
            let superseded = supersededReplacement ?? debouncedTarget
            let pendingReplacement = applicable.map { mode in
                supersededReplacement?.replacement.map { prior in mode.retargeted(to: prior.targetID) } ?? mode
            }

            var request = rawRequest
            request.replacement = pendingReplacement
            if let superseded {
                request.position = superseded.position
                request.eligibleAt = rawRequest.debounce > .zero ? now.advanced(by: rawRequest.debounce) : superseded.eligibleAt
                _ = dequeue(superseded.id, from: &laneState, finishing: .replaced)
            } else {
                request.position = state.nextPosition
                state.nextPosition &+= 1
                request.eligibleAt = now.advanced(by: request.debounce > .zero ? request.debounce : request.delay)
            }

            laneState.waiting[request.id] = request
            if let replacementTarget = pendingReplacement?.targetID {
                laneState.replacements[replacementTarget] = request.id
            }
            state.lanes[lane] = laneState
            markLane(lane)
            admitLane(lane, now: now)
        }

        private mutating func refreshResolved(id: UUID, result: OverlayRefreshResult, now: OverlayInstant) {
            if let lane = state.laneContainingWaiting(id), var laneState = state.lanes[lane], var request = laneState.waiting[id] {
                switch result {
                    case .current:
                        laneState.waiting[id] = request
                        state.lanes[lane] = laneState
                        admitLane(lane, now: now)
                    case .deferred:
                        request.eligibleAt = max(request.eligibleAt, now)
                        laneState.waiting[id] = request
                        state.lanes[lane] = laneState
                    case .withdrawn:
                        _ = dequeue(id, from: &laneState, finishing: .withdrawn)
                        state.lanes[lane] = laneState.isEmpty ? nil : laneState
                        markLane(lane)
                        admitLane(lane, now: now)
                }
                return
            }

            guard let location = state.slotLocation(for: id),
                let slotEntries = state.lanes[location.lane]?.slots[location.slotID]
            else { return }

            var entry = slotEntries[location.index]
            switch result {
                case .current(let disablesAnimations):
                    let wasPresenting = entry.phase == .presenting
                    entry.isRefreshDeferred = false
                    if entry.installation == .pending {
                        entry.entranceDisablesAnimations = disablesAnimations
                    }
                    if wasPresenting, entry.request.backend != .inWindow {
                        entry.phase = .presented
                    }
                    state.lanes[location.lane]?.slots[location.slotID]?[location.index] = entry
                    if wasPresenting, location.index > 0 {
                        let predecessor = slotEntries[location.index - 1]
                        if entry.request.backend != .inWindow || predecessor.installation == .pending {
                            beginDeparture(id: predecessor.id, lane: location.lane, reason: .replaced, disablesAnimations: disablesAnimations, now: now)
                        }
                    }
                    if wasPresenting, entry.request.backend != .inWindow {
                        effects.append(.presentBackend(id: entry.id, backend: entry.request.backend, placement: entry.request.placement))
                        effects.append(.publishPhase(id: entry.id, phase: .presented))
                        updateReadings(now: now)
                    }
                    admitLane(location.lane, now: now)
                case .deferred:
                    entry.isRefreshDeferred = true
                    state.lanes[location.lane]?.slots[location.slotID]?[location.index] = entry
                case .withdrawn:
                    beginDeparture(id: id, lane: location.lane, reason: .withdrawn, disablesAnimations: entry.entranceDisablesAnimations, now: now)
                    admitLane(location.lane, now: now)
            }
        }

        private mutating func sourceChanged(id: UUID, now: OverlayInstant) {
            if let lane = state.laneContainingWaiting(id) {
                admitLane(lane, now: now)
                return
            }
            let nextRevision = state.nextRevision &+ 1
            let lane = state.modifyEntry(id: id) { _, _, _, _, entry in
                guard entry.isRefreshDeferred else { return false }
                entry.isRefreshDeferred = false
                entry.refreshRevision = nextRevision
                return true
            }
            if let lane {
                state.nextRevision = nextRevision
                markLane(lane)
            }
        }

        // --- [LIFECYCLE]

        private mutating func install(id: UUID, mountID: UUID, now: OverlayInstant) {
            guard state.mountID == mountID else { return }
            let previousBackdrop = state.currentBackdropOwner?.id
            var contextInfo: (lane: OverlayLane, predecessorID: UUID?, entranceDisablesAnimations: Bool)?
            let lane = state.modifyEntry(id: id) { lane, _, index, slotEntries, entry in
                guard entry.phase.isLive, !entry.isInstalled else { return false }
                entry.installation = .installed
                let predecessorID = slotEntries.prefix(index).last { item in item.phase.isLive }?.id
                contextInfo = (lane, predecessorID, entry.entranceDisablesAnimations)
                return true
            }
            guard let lane, let contextInfo else { return }
            if state.currentBackdropOwner?.id != previousBackdrop {
                state.backdropDisablesAnimations = contextInfo.entranceDisablesAnimations
            }
            if let predecessorID = contextInfo.predecessorID {
                beginDeparture(
                    id: predecessorID,
                    lane: lane,
                    reason: .replaced,
                    disablesAnimations: contextInfo.entranceDisablesAnimations,
                    now: now,
                )
            }
            updateReadings(now: now)
            markLane(lane)
        }

        private mutating func didPresent(id: UUID, mountID: UUID, now: OverlayInstant) {
            guard state.mountID == mountID else { return }
            let lane = state.modifyEntry(id: id) { _, _, _, _, entry in
                guard entry.isInstalled, entry.phase == .presenting else { return false }
                entry.phase = .presented
                return true
            }
            guard let lane else { return }
            effects.append(.publishPhase(id: id, phase: .presented))
            updateReadings(now: now)
            markLane(lane)
        }

        private mutating func didRemove(id: UUID, mountID: UUID, now: OverlayInstant) {
            guard state.mountID == mountID,
                let location = state.slotLocation(for: id),
                let entries = state.lanes[location.lane]?.slots[location.slotID],
                let reason = entries[location.index].phase[case: \.dismissing]
            else { return }
            removeEntry(id: id, lane: location.lane, reason: reason, now: now)
            admitLane(location.lane, now: now)
        }

        private mutating func requestDismiss(
            id: UUID,
            reason: OverlayCloseReason,
            disablesAnimations: Bool,
            now: OverlayInstant,
        ) {
            if let lane = state.laneContainingWaiting(id), var laneState = state.lanes[lane] {
                _ = dequeue(id, from: &laneState, finishing: reason.endReason)
                state.lanes[lane] = laneState.isEmpty ? nil : laneState
                markLane(lane)
                admitLane(lane, now: now)
                return
            }

            guard let location = state.slotLocation(for: id),
                let entry = state.lanes[location.lane]?.slots[location.slotID]?[location.index],
                entry.phase.isLive,
                !reason.isInteractive || entry.request.allowsInteractiveDismissal
            else { return }

            if reason.allowsVeto, entry.request.hasCloseVeto {
                guard !entry.phase.is(\.awaitingCloseVeto) else { return }
                var updated = entry
                updated.phase = .awaitingCloseVeto(reason)
                state.lanes[location.lane]?.slots[location.slotID]?[location.index] = updated
                effects.append(.publishPhase(id: id, phase: .awaitingCloseVeto(reason)))
                effects.append(.evaluateCloseVeto(id: id, reason: reason))
                updateReadings(now: now)
                markLane(location.lane)
                return
            }

            beginDeparture(id: id, lane: location.lane, reason: reason.endReason, disablesAnimations: disablesAnimations, now: now)
            admitLane(location.lane, now: now)
        }

        private mutating func dismissUnlessBeingReplaced(id: UUID, now: OverlayInstant) {
            guard let location = state.slotLocation(for: id),
                let laneState = state.lanes[location.lane],
                laneState.replacements[id] == nil
            else { return }
            requestDismiss(id: id, reason: .programmatic, disablesAnimations: false, now: now)
        }

        private mutating func dismissAll(lane targetLane: OverlayLane?, now: OverlayInstant) {
            let targets = targetLane.map { single in [single] } ?? Array(state.lanes.keys)
            for lane in targets {
                guard var laneState = state.lanes[lane] else { continue }
                for id in Array(laneState.waiting.keys) {
                    _ = dequeue(id, from: &laneState, finishing: .dismissed)
                }
                state.lanes[lane] = laneState.isEmpty ? nil : laneState
                let liveIDs = laneState.slots.values.joined().filter(\.phase.isLive).map(\.id)
                for id in liveIDs {
                    beginDeparture(id: id, lane: lane, reason: .dismissed, disablesAnimations: false, now: now)
                }
                admitLane(lane, now: now)
                markLane(lane)
            }
        }

        private mutating func escapePressed(mountID: UUID, now: OverlayInstant) {
            guard state.mountID == mountID,
                state.acceptsInput,
                let top = state.topInteractiveEntry,
                top.request.allowsInteractiveDismissal
            else { return }

            if top.request.requiresTwoStageEscape, !top.isEscapeArmed {
                let lane = state.modifyEntry(id: top.id) { _, _, _, _, entry in
                    entry.isEscapeArmed = true
                    return true
                }
                if let lane {
                    effects.append(.announceEscapeArmed)
                    markLane(lane)
                }
                return
            }

            requestDismiss(id: top.id, reason: .escape, disablesAnimations: false, now: now)
        }

        private mutating func disarmEscape(id: UUID) {
            let lane = state.modifyEntry(id: id) { _, _, _, _, entry in
                guard entry.isEscapeArmed else { return false }
                entry.isEscapeArmed = false
                return true
            }
            if let lane { markLane(lane) }
        }

        private mutating func closeVetoResolved(
            id: UUID,
            reason: OverlayCloseReason,
            decision: OverlayCloseDecision,
            now: OverlayInstant,
        ) {
            guard let location = state.slotLocation(for: id),
                let entry = state.lanes[location.lane]?.slots[location.slotID]?[location.index],
                entry.phase == .awaitingCloseVeto(reason)
            else { return }

            switch decision {
                case .allow:
                    beginDeparture(id: id, lane: location.lane, reason: reason.endReason, disablesAnimations: false, now: now)
                    admitLane(location.lane, now: now)
                case .refuse:
                    let restored: OverlayLifecyclePhase = entry.isInstalled ? .presented : .presenting
                    _ = state.modifyEntry(id: id) { _, _, _, _, target in
                        target.phase = restored
                        target.isEscapeArmed = false
                        return true
                    }
                    if entry.request.backend != .inWindow {
                        effects.append(.presentBackend(id: id, backend: entry.request.backend, placement: entry.request.placement))
                    }
                    effects.append(.publishPhase(id: id, phase: restored))
                    updateReadings(now: now)
                    markLane(location.lane)
            }
        }

        private mutating func hoverChanged(id: UUID, isHovered: Bool, mountID: UUID, now: OverlayInstant) {
            let modal = state.currentModal
            let acceptsInput = state.acceptsInput
            guard state.mountID == mountID else { return }
            let updatedLane = state.modifyEntry(id: id) { _, _, _, _, entry in
                guard entry.isInstalled,
                    entry.phase.isLive,
                    entry.isHovered != isHovered,
                    !isHovered || (acceptsInput && (modal == nil || modal?.id == id))
                else { return false }
                entry.isHovered = isHovered
                return true
            }
            if updatedLane != nil { updateReadings(now: now) }
        }

        private mutating func readingHeldChanged(id: UUID, isHeld: Bool, now: OverlayInstant) {
            let updatedLane = state.modifyEntry(id: id) { _, _, _, _, entry in
                guard entry.phase.isLive,
                    entry.request.timeout != nil,
                    entry.isReadingHeld != isHeld
                else { return false }
                entry.isReadingHeld = isHeld
                return true
            }
            if updatedLane != nil { updateReadings(now: now) }
        }

        private mutating func handleWakeup(now: OverlayInstant) {
            let expired: [(UUID, OverlayLane)] = state.lanes.flatMap { lane, laneState in
                laneState.slots.values.joined().compactMap { entry in
                    guard entry.phase == .presented, let deadline = entry.timeoutDeadline, deadline <= now else { return nil }
                    return (entry.id, lane)
                }
            }
            for (id, lane) in expired {
                beginDeparture(id: id, lane: lane, reason: .timedOut, disablesAnimations: false, now: now)
            }

            for lane in Array(state.lanes.keys) {
                if let refill = state.lanes[lane]?.refillUntil, refill <= now {
                    state.lanes[lane]?.refillUntil = nil
                }
                admitLane(lane, now: now)
            }
            updateReadings(now: now)
        }

        // --- [MOUNT]

        private mutating func attach(mountID: UUID, isActive: Bool, clickThrough: Bool, now: OverlayInstant) {
            guard state.mountID == nil, !state.isInvalidated else { return }
            state.mountID = mountID
            state.activationID = isActive ? state.allocateActivationID() : nil
            state.clickThrough = clickThrough
            emitCanvas()
            refreshAllLanes(now: now)
        }

        private mutating func setActive(isActive: Bool, clickThrough: Bool, mountID: UUID, now: OverlayInstant) {
            guard !state.isInvalidated,
                state.mountID == mountID,
                state.isPresentationActive != isActive || state.clickThrough != clickThrough
            else { return }

            state.clickThrough = clickThrough
            if state.isPresentationActive != isActive {
                state.activationID = isActive ? state.allocateActivationID() : nil
                if !isActive {
                    state.forEachEntry { _, entry in entry.isEscapeArmed = false }
                    settleDepartures(now: now)
                }
            }
            emitCanvas()
            refreshAllLanes(now: now)
        }

        private mutating func detach(mountID: UUID, now: OverlayInstant) {
            guard state.mountID == mountID else { return }
            state.mountID = nil
            state.activationID = nil
            state.forEachEntry { _, entry in
                if entry.request.backend == .inWindow, entry.isInstalled {
                    entry.installation = .detached
                }
                entry.isHovered = false
                entry.isEscapeArmed = false
            }
            settleDepartures(now: now)
            emitCanvas()
            refreshAllLanes(now: now)
        }

        // --- [ADMISSION]

        private mutating func admitLane(_ lane: OverlayLane, now: OverlayInstant) {
            guard state.isEffectivelyActive, var laneState = state.lanes[lane] else { return }
            let policy = laneState.activeQueuePolicy(fallback: state.defaultQueue ?? lane.defaultQueue)
            let leaseFloor = state.highestLeasePriority(in: lane)

            while true {
                let canAdmit = laneState.occupiedSlotCount(policy: policy) < policy.capacity && laneState.refillUntil == nil
                let candidates: [OverlayRequestState] =
                    if canAdmit || (policy.preemptsLowerPriority && laneState.refillUntil == nil) {
                        Array(laneState.waiting.values)
                    } else {
                        laneState.replacements.values.compactMap { waitingID in laneState.waiting[waitingID] }
                    }

                let next =
                    candidates
                    .filter { request in
                        request.eligibleAt <= now && (leaseFloor.map { floor in request.priority >= floor } ?? true)
                    }
                    .min { lhs, rhs in lhs.isOrderedBefore(rhs, order: policy.displayOrder) }

                guard let next else { break }

                let isReplacement = next.replacement != nil
                if !isReplacement, !canAdmit {
                    if laneState.refillUntil == nil,
                        policy.preemptsLowerPriority,
                        let victim = lowestPriorityActiveEntry(in: laneState),
                        next.priority > victim.request.priority
                    {
                        state.lanes[lane] = laneState
                        beginDeparture(id: victim.id, lane: lane, reason: .replaced, disablesAnimations: false, now: now)
                        guard let updated = state.lanes[lane] else { return }
                        laneState = updated
                        continue
                    }
                    break
                }

                let destination: (slotID: UUID, existing: [OverlaySlotEntry])? =
                    if let replacement = next.replacement {
                        reservedSlot(for: replacement.targetID, in: laneState)
                    } else if canAdmit {
                        (next.id, [])
                    } else {
                        nil
                    }

                guard let (slotID, existing) = destination else {
                    _ = dequeue(next.id, from: &laneState, finishing: .replacementUnavailable)
                    state.lanes[lane] = laneState
                    markLane(lane)
                    continue
                }

                _ = dequeue(next.id, from: &laneState, finishing: nil)
                let defersPresentationUntilRefresh = next.hasRefreshSource
                let initialPhase: OverlayLifecyclePhase =
                    (next.backend == .inWindow || defersPresentationUntilRefresh) ? .presenting : .presented
                let entry = OverlaySlotEntry(request: next, phase: initialPhase)
                laneState.slots[slotID] = existing + [entry]
                if existing.isEmpty,
                    next.refillDelay > .zero || state.defaultRefillDelay > .zero,
                    laneState.waiting.count > laneState.replacements.count
                {
                    laneState.refillUntil = now.advanced(by: max(next.refillDelay, state.defaultRefillDelay))
                }
                state.lanes[lane] = laneState

                effects.append(.publishPhase(id: entry.id, phase: .presenting))
                markLane(lane)
                if defersPresentationUntilRefresh {
                    effects.append(.refreshSource(id: entry.id, installation: .pending))
                    break
                }
                if let predecessor = existing.last, entry.request.backend != .inWindow || predecessor.installation == .pending {
                    beginDeparture(
                        id: predecessor.id,
                        lane: lane,
                        reason: .replaced,
                        disablesAnimations: entry.entranceDisablesAnimations,
                        now: now,
                    )
                }
                if entry.request.backend != .inWindow {
                    effects.append(.presentBackend(id: entry.id, backend: entry.request.backend, placement: entry.request.placement))
                    effects.append(.publishPhase(id: entry.id, phase: .presented))
                    updateReadings(now: now)
                }
                guard let refreshed = state.lanes[lane] else { break }
                laneState = refreshed
            }
            state.lanes[lane] = laneState.isEmpty ? nil : laneState
        }

        private mutating func preemptLowerPriorityForLease(lane: OverlayLane, priority: Int, now: OverlayInstant) {
            guard let laneState = state.lanes[lane] else { return }
            let victims = laneState.slots.values.joined().filter { entry in
                entry.phase.isLive && entry.request.priority < priority
            }
            for victim in victims {
                beginDeparture(id: victim.id, lane: lane, reason: .replaced, disablesAnimations: false, now: now)
            }
        }

        // --- [DEPARTURE]

        private mutating func beginDeparture(
            id: UUID,
            lane: OverlayLane,
            reason: OverlayEndReason,
            disablesAnimations: Bool,
            now: OverlayInstant,
        ) {
            guard var laneState = state.lanes[lane],
                let match = laneState.slotLocation(for: id),
                var entries = laneState.slots[match.slotID]
            else { return }

            var entry = entries[match.index]
            guard entry.phase.isLive else { return }

            if let successorID = laneState.replacements[id], let replacement = laneState.waiting[successorID]?.replacement {
                switch replacement {
                    case .preferred:
                        let predecessorID = entries.prefix(match.index).last { candidate in candidate.phase.isLive }?.id
                        laneState.waiting[successorID]?.replacement = predecessorID.map { replacement.retargeted(to: $0) }
                        laneState.replacements[id] = nil
                        if let predecessorID {
                            laneState.replacements[predecessorID] = successorID
                        }
                    case .required:
                        _ = dequeue(successorID, from: &laneState, finishing: .replacementUnavailable)
                }
            }

            entry.isReadingHeld = false
            entry.isEscapeArmed = false
            entry.timeoutDeadline = nil
            entry.exitDisablesAnimations = disablesAnimations
            entries[match.index] = entry
            laneState.slots[match.slotID] = entries
            state.lanes[lane] = laneState

            if state.isPresentationActive, entry.isInstalled, entry.request.backend == .inWindow {
                state.lanes[lane]?.slots[match.slotID]?[match.index].phase = .dismissing(reason)
                effects.append(.publishPhase(id: id, phase: .dismissing(reason)))
                markLane(lane)
            } else {
                if entry.request.backend != .inWindow {
                    effects.append(.dismissBackend(id: id, animated: !disablesAnimations))
                }
                removeEntry(id: id, lane: lane, reason: reason, now: now)
            }
        }

        private mutating func removeEntry(
            id: UUID,
            lane: OverlayLane,
            reason: OverlayEndReason,
            now: OverlayInstant,
        ) {
            guard var laneState = state.lanes[lane],
                let match = laneState.slotLocation(for: id),
                let slotEntries = laneState.slots[match.slotID]
            else { return }

            let removed = slotEntries[match.index]
            let policy = laneState.activeQueuePolicy(fallback: state.defaultQueue ?? lane.defaultQueue)
            let wasFull = laneState.occupiedSlotCount(policy: policy) >= policy.capacity
            let affectsBackdrop = slotEntries.contains { entry in entry.isInstalled && entry.request.interaction.isModal }
            let previousBackdrop = affectsBackdrop ? state.currentBackdropOwner?.id : nil

            let remaining = slotEntries.filter { entry in entry.id != id }
            laneState.slots[match.slotID] = remaining.isEmpty ? nil : remaining
            if remaining.isEmpty, wasFull, reason != .replaced,
                removed.request.refillDelay > .zero || state.defaultRefillDelay > .zero,
                laneState.waiting.count > laneState.replacements.count
            {
                laneState.refillUntil = now.advanced(by: max(removed.request.refillDelay, state.defaultRefillDelay))
            }
            state.lanes[lane] = laneState.isEmpty ? nil : laneState

            if affectsBackdrop, state.currentBackdropOwner?.id != previousBackdrop {
                state.backdropDisablesAnimations = removed.exitDisablesAnimations
            }
            effects.append(.publishPhase(id: id, phase: .finished(reason)))
            effects.append(.resolveHandle(id: id, outcome: reason))
            markLane(lane)
        }

        private mutating func settleDepartures(now: OverlayInstant) {
            let departing: [(UUID, OverlayLane, OverlayEndReason)] = state.lanes.flatMap { lane, laneState in
                laneState.slots.values.joined().compactMap { entry -> (UUID, OverlayLane, OverlayEndReason)? in
                    entry.phase[case: \.dismissing].map { reason in (entry.id, lane, reason) }
                }
            }
            for (id, lane, reason) in departing {
                removeEntry(id: id, lane: lane, reason: reason, now: now)
            }
        }

        private mutating func retireAll(reason: OverlayEndReason, now: OverlayInstant) {
            state.activationID = nil
            state.leases.removeAll()
            for lane in Array(state.lanes.keys) {
                guard var laneState = state.lanes[lane] else { continue }
                for request in laneState.waiting.values.sorted(by: { lhs, rhs in lhs.position < rhs.position }) {
                    _ = dequeue(request.id, from: &laneState, finishing: reason)
                }
                let slottedEntries = Array(laneState.slots.values.joined())
                laneState.slots.removeAll()
                laneState.refillUntil = nil
                state.lanes[lane] = nil
                for entry in slottedEntries {
                    let resolved = entry.phase[case: \.dismissing] ?? reason
                    if entry.request.backend != .inWindow {
                        effects.append(.dismissBackend(id: entry.id, animated: false))
                    }
                    effects.append(.publishPhase(id: entry.id, phase: .finished(resolved)))
                    effects.append(.resolveHandle(id: entry.id, outcome: resolved))
                }
                markLane(lane)
            }
            state.backdropDisablesAnimations = true
            updateReadings(now: now)
        }

        // --- [TIMEOUT_AND_QUEUE_QUERIES]

        private mutating func refreshAllLanes(now: OverlayInstant) {
            for lane in Array(state.lanes.keys) {
                admitLane(lane, now: now)
            }
            updateReadings(now: now)
        }

        private mutating func updateReadings(now: OverlayInstant) {
            let modalID = state.currentModal?.id
            let isPresentationActive = state.isPresentationActive
            let acceptsInput = state.acceptsInput
            let isSuspended = state.isSuspended
            let isPaused = state.renderActivity.isPaused
            var announcements: [AttributedString] = []

            state.forEachEntry { _, entry in
                guard entry.phase.isLive else { return }
                let visible = isPresentationActive && entry.isInstalled && (modalID == nil || modalID == entry.id)
                let accessible = visible && acceptsInput
                if !accessible {
                    entry.isHovered = false
                    entry.isReadingHeld = false
                }
                let shouldRun =
                    visible
                    && (accessible || !entry.request.interaction.acceptsInput)
                    && !isSuspended
                    && !isPaused
                    && entry.phase == .presented
                    && !entry.isHovered
                    && !entry.isReadingHeld

                if accessible, let announcement = entry.pendingAnnouncement {
                    entry.pendingAnnouncement = nil
                    announcements.append(announcement)
                }
                if shouldRun, let remaining = entry.remainingTimeout {
                    if entry.timeoutDeadline == nil {
                        entry.timeoutDeadline = now.advanced(by: remaining)
                    }
                } else if let deadline = entry.timeoutDeadline {
                    entry.remainingTimeout = max(.zero, now.duration(to: deadline))
                    entry.timeoutDeadline = nil
                }
            }
            effects.append(contentsOf: announcements.map(OverlayEffect.postAnnouncement))
        }

        private func canReplace(_ id: UUID) -> Bool {
            state.waitingRequest(id: id) != nil
                || state.lanes.values.contains { lane in
                    lane.slots.values.contains { entries in
                        entries.last?.id == id && entries.last?.phase.isLive == true
                    }
                }
        }

        private func reservedSlot(
            for id: UUID,
            in laneState: OverlayLaneState,
        ) -> (slotID: UUID, existing: [OverlaySlotEntry])? {
            laneState.slots
                .first { slot in slot.value.last?.id == id && slot.value.last?.phase.isLive == true }
                .map { pair in (pair.key, pair.value) }
        }

        private func lowestPriorityActiveEntry(in laneState: OverlayLaneState) -> OverlaySlotEntry? {
            laneState.slots.values.joined()
                .filter(\.phase.isLive)
                .min { lhs, rhs in
                    (lhs.request.priority, rhs.request.position) < (rhs.request.priority, lhs.request.position)
                }
        }

        @discardableResult
        private mutating func dequeue(
            _ id: UUID,
            from laneState: inout OverlayLaneState,
            finishing reason: OverlayEndReason?,
        ) -> OverlayRequestState? {
            guard let request = laneState.waiting.removeValue(forKey: id) else { return nil }
            if let targetID = request.replacement?.targetID, laneState.replacements[targetID] == id {
                laneState.replacements[targetID] = nil
            }
            if let reason {
                effects.append(.publishPhase(id: id, phase: .finished(reason)))
                effects.append(.resolveHandle(id: id, outcome: reason))
            }
            return request
        }

        func nextWakeupDeadline(now: OverlayInstant) -> OverlayInstant? {
            let timeoutDeadlines = state.lanes.values
                .flatMap { lane in lane.slots.values.joined() }
                .compactMap(\.timeoutDeadline)
            guard state.isEffectivelyActive else {
                return timeoutDeadlines.min()
            }
            let waitingDeadlines = state.lanes.values.flatMap { laneState in
                laneState.waiting.values.compactMap { request -> OverlayInstant? in
                    let effectiveEligible: OverlayInstant =
                        request.replacement == nil
                        ? laneState.refillUntil.map { refill in max(request.eligibleAt, refill) } ?? request.eligibleAt
                        : request.eligibleAt
                    return effectiveEligible > now ? effectiveEligible : nil
                }
            }
            let refillDeadlines = state.lanes.values.compactMap { laneState in
                laneState.refillUntil.flatMap { refill in refill > now ? refill : nil }
            }
            return [timeoutDeadlines, waitingDeadlines, refillDeadlines].joined().min()
        }
    }
}
