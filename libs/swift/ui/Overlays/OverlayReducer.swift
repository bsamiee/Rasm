public import CasePaths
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
    public var isHovered: Bool = false
    public var isReadingHeld: Bool = false
    public var isEscapeArmed: Bool = false
    public var isRefreshDeferred: Bool = false
    public var refreshRevision: UUID?
    public var remainingTimeout: Duration?
    public var timeoutDeadline: OverlayInstant?
    public var entranceDisablesAnimations: Bool = false
    public var exitDisablesAnimations: Bool = false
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
            : slots.values.count { entries in entries.contains(\.phase.isLive) }
    }

    public var isEmpty: Bool {
        slots.isEmpty && waiting.isEmpty && refillUntil == nil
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
    public let activationID: UUID?
    public let isWindowActive: Bool
    public let clickThrough: Bool
    public let isSuspended: Bool
    public let renderActivity: RenderActivity
    public let isInvalidated: Bool
    public let lanes: [OverlayLane: LaneSnapshot]
}

public struct OverlayReducerState: Equatable, Sendable {
    public var defaultQueue: OverlayQueue?
    public var defaultRefillDelay: Duration
    public var mountID: UUID?
    public var activationID: UUID?
    public var clickThrough = false
    public var isSuspended = false
    public var renderActivity: RenderActivity = .active
    public var isInvalidated = false
    public var nextPosition: UInt64 = 0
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
        if let modal = currentModal { return modal }
        return orderedEntries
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

    public func highestLeasePriority(in lane: OverlayLane) -> Int? {
        leases.values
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
        let queued = Array(state.waiting.keys)
        let laneLeases = leases.values.filter { lease in lease.lane == lane }
        return OverlaySnapshot.LaneSnapshot(active: active, queued: queued, leases: laneLeases)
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
        for lane in lanes.values {
            if let found = lane.slots.values.joined().first(where: { entry in entry.id == id }) {
                return found
            }
        }
        return nil
    }

    public func waitingRequest(id: UUID) -> OverlayRequestState? {
        for lane in lanes.values {
            if let found = lane.waiting[id] {
                return found
            }
        }
        return nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum OverlayReducer: Sendable {
    public static func reduce(_ state: inout OverlayReducerState, event: OverlayEvent) -> [OverlayEffect] {
        var context = ReductionContext()
        apply(event, to: &state, context: &context)
        let deadline = nextWakeupDeadline(in: state)
        if state.lastScheduledWakeup != deadline {
            state.lastScheduledWakeup = deadline
            context.effects.append(.scheduleWakeup(at: deadline))
        }
        return context.effects
    }

    // --- [DISPATCH]

    private struct ReductionContext {
        var effects: [OverlayEffect] = []
        var touchedLanes: Set<OverlayLane> = []
        var canvasDirty = false

        mutating func markLane(_ lane: OverlayLane) {
            if touchedLanes.insert(lane).inserted {
                effects.append(.publishLane(lane))
            }
            markCanvas()
        }

        mutating func markCanvas() {
            guard !canvasDirty else { return }
            canvasDirty = true
            effects.append(.publishCanvas)
        }
    }

    private static func apply(
        _ event: OverlayEvent,
        to state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        switch event {
            case .submit(let request, let now):
                handleSubmit(request, now: now, state: &state, context: &context)
            case .refreshResolved(let id, let result, let now):
                handleRefreshResolved(id: id, result: result, now: now, state: &state, context: &context)
            case .sourceChanged(let id, let now):
                handleSourceChanged(id: id, now: now, state: &state, context: &context)
            case .install(let id, let mountID, let now):
                handleInstall(id: id, mountID: mountID, now: now, state: &state, context: &context)
            case .didPresent(let id, let mountID, let now):
                handleDidPresent(id: id, mountID: mountID, now: now, state: &state, context: &context)
            case .didRemove(let id, let mountID, let now):
                handleDidRemove(id: id, mountID: mountID, now: now, state: &state, context: &context)
            case .requestDismiss(let id, let reason, let disablesAnimations, let now):
                handleRequestDismiss(id: id, reason: reason, disablesAnimations: disablesAnimations, now: now, state: &state, context: &context)
            case .requestDismissUnlessBeingReplaced(let id, let now):
                handleDismissUnlessBeingReplaced(id: id, now: now, state: &state, context: &context)
            case .dismissAll(let lane, let now):
                handleDismissAll(lane: lane, now: now, state: &state, context: &context)
            case .escapePressed(let mountID, let now):
                handleEscapePressed(mountID: mountID, now: now, state: &state, context: &context)
            case .disarmEscape(let id):
                handleDisarmEscape(id: id, state: &state, context: &context)
            case .closeVetoResolved(let id, let reason, let decision, let now):
                handleCloseVetoResolved(id: id, reason: reason, decision: decision, now: now, state: &state, context: &context)
            case .hoverChanged(let id, let isHovered, let mountID, let now):
                handleHoverChanged(id: id, isHovered: isHovered, mountID: mountID, now: now, state: &state, context: &context)
            case .readingHeldChanged(let id, let isHeld, let now):
                handleReadingHeldChanged(id: id, isHeld: isHeld, now: now, state: &state, context: &context)
            case .wakeupFired(let now):
                handleWakeup(now: now, state: &state, context: &context)
            case .attach(let mountID, let isActive, let clickThrough, let now):
                handleAttach(mountID: mountID, isActive: isActive, clickThrough: clickThrough, now: now, state: &state, context: &context)
            case .setActive(let isActive, let clickThrough, let mountID, let now):
                handleSetActive(isActive: isActive, clickThrough: clickThrough, mountID: mountID, now: now, state: &state, context: &context)
            case .detach(let mountID, let now):
                handleDetach(mountID: mountID, now: now, state: &state, context: &context)
            case .setSuspended(let suspended, let now):
                guard state.isSuspended != suspended else { return }
                state.isSuspended = suspended
                refreshAllLanes(now: now, state: &state, context: &context)
            case .setRenderActivity(let activity, let now):
                guard state.renderActivity != activity else { return }
                state.renderActivity = activity
                refreshAllLanes(now: now, state: &state, context: &context)
            case .acquireLease(let id, let lane, let priority, let now):
                state.leases[id] = OverlayLeaseRecord(id: id, lane: lane, priority: priority)
                preemptLowerPriorityForLease(lane: lane, priority: priority, now: now, state: &state, context: &context)
                context.markLane(lane)
            case .releaseLease(let id, let now):
                guard let lease = state.leases.removeValue(forKey: id) else { return }
                admitLane(lease.lane, now: now, state: &state, context: &context)
                context.markLane(lease.lane)
            case .invalidate(let now):
                guard !state.isInvalidated else { return }
                state.isInvalidated = true
                retireAll(reason: .invalidated, now: now, state: &state, context: &context)
            case .ownerReleased(let now):
                retireAll(reason: .ownerReleased, now: now, state: &state, context: &context)
        }
    }

    // --- [SUBMISSION]

    private static func handleSubmit(
        _ rawRequest: OverlayRequestState,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        if state.isInvalidated {
            context.effects.append(.resolveHandle(id: rawRequest.id, outcome: .invalidated))
            return
        }
        if case .required(let targetID)? = rawRequest.replacement, !canReplace(targetID, in: state) {
            context.effects.append(.resolveHandle(id: rawRequest.id, outcome: .replacementUnavailable))
            return
        }

        let lane = rawRequest.lane
        var laneState = state.lanes[lane] ?? OverlayLaneState()
        let applicable = rawRequest.replacement.flatMap { mode in canReplace(mode.targetID, in: state) ? mode : nil }
        let targetID = applicable?.targetID
        let supersededReplacement = targetID.flatMap { target in
            laneState.replacements[target].flatMap { waitingID in laneState.waiting[waitingID] }
        }
        let debouncedTarget: OverlayRequestState? =
            if rawRequest.debounce > .zero {
                laneState.waiting.values.first { candidate in
                    candidate.debounce > .zero && candidate.debounceKey == rawRequest.debounceKey
                }
            } else {
                nil
            }
        let superseded = supersededReplacement ?? debouncedTarget
        let pendingReplacement: OverlayReplacementMode? = applicable.flatMap { mode in
            guard let supersededReplacement else { return mode }
            return supersededReplacement.replacement.map { prior in mode.retargeted(to: prior.targetID) }
        }

        var request = rawRequest
        request.replacement = pendingReplacement
        if let superseded {
            request.position = superseded.position
            request.eligibleAt =
                rawRequest.debounce > .zero
                ? now.advanced(by: rawRequest.debounce)
                : superseded.eligibleAt
            _ = dequeue(superseded.id, from: &laneState, finishing: .replaced, context: &context)
        } else {
            request.position = state.nextPosition
            state.nextPosition &+= 1
            let initialDelay = request.debounce > .zero ? request.debounce : request.delay
            request.eligibleAt = now.advanced(by: initialDelay)
        }

        laneState.waiting[request.id] = request
        if let replacementTarget = pendingReplacement?.targetID {
            laneState.replacements[replacementTarget] = request.id
        }
        state.lanes[lane] = laneState
        context.markLane(lane)

        if request.hasRefreshSource {
            context.effects.append(.refreshSource(id: request.id, installation: .pending))
            return
        }
        admitLane(lane, now: now, state: &state, context: &context)
    }

    private static func handleRefreshResolved(
        id: UUID,
        result: OverlayRefreshResult,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        if let lane = laneContainingWaiting(id, in: state), var laneState = state.lanes[lane], var request = laneState.waiting[id] {
            switch result {
                case .current:
                    laneState.waiting[id] = request
                    state.lanes[lane] = laneState
                    admitLane(lane, now: now, state: &state, context: &context)
                case .deferred:
                    request.eligibleAt = max(request.eligibleAt, now)
                    laneState.waiting[id] = request
                    state.lanes[lane] = laneState
                case .withdrawn:
                    _ = dequeue(id, from: &laneState, finishing: .withdrawn, context: &context)
                    state.lanes[lane] = laneState.isEmpty ? nil : laneState
                    context.markLane(lane)
                    admitLane(lane, now: now, state: &state, context: &context)
            }
            return
        }

        guard let location = slotLocation(for: id, in: state),
            var laneState = state.lanes[location.lane],
            var entries = laneState.slots[location.slotID]
        else { return }

        var entry = entries[location.index]
        switch result {
            case .current(let disablesAnimations):
                entry.isRefreshDeferred = false
                if entry.installation == .pending {
                    entry.entranceDisablesAnimations = disablesAnimations
                }
                entries[location.index] = entry
                laneState.slots[location.slotID] = entries
                state.lanes[location.lane] = laneState
            case .deferred:
                entry.isRefreshDeferred = true
                entries[location.slotID] = entry
                laneState.slots[location.slotID] = entries
                state.lanes[location.lane] = laneState
            case .withdrawn:
                beginDeparture(
                    id: id,
                    lane: location.lane,
                    reason: .withdrawn,
                    disablesAnimations: entry.entranceDisablesAnimations,
                    now: now,
                    state: &state,
                    context: &context,
                )
                admitLane(location.lane, now: now, state: &state, context: &context)
        }
    }

    private static func handleSourceChanged(
        id: UUID,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        if let lane = laneContainingWaiting(id, in: state) {
            admitLane(lane, now: now, state: &state, context: &context)
            return
        }
        guard let location = slotLocation(for: id, in: state),
            var laneState = state.lanes[location.lane],
            var entries = laneState.slots[location.slotID],
            entries[location.index].isRefreshDeferred
        else { return }
        entries[location.index].isRefreshDeferred = false
        entries[location.index].refreshRevision = UUID()
        laneState.slots[location.slotID] = entries
        state.lanes[location.lane] = laneState
        context.markLane(location.lane)
    }

    // --- [LIFECYCLE]

    private static func handleInstall(
        id: UUID,
        mountID: UUID,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard state.mountID == mountID,
            let location = slotLocation(for: id, in: state),
            var laneState = state.lanes[location.lane],
            var entries = laneState.slots[location.slotID],
            entries[location.index].phase.isLive,
            !entries[location.index].isInstalled
        else { return }

        let previousBackdrop = state.currentBackdropOwner?.id
        entries[location.index].installation = .installed
        laneState.slots[location.slotID] = entries
        state.lanes[location.lane] = laneState

        if state.currentBackdropOwner?.id != previousBackdrop {
            state.backdropDisablesAnimations = entries[location.index].entranceDisablesAnimations
        }

        if let predecessor = entries.prefix(location.index).last(where: { item in item.phase.isLive }) {
            beginDeparture(
                id: predecessor.id,
                lane: location.lane,
                reason: .replaced,
                disablesAnimations: entries[location.index].entranceDisablesAnimations,
                now: now,
                state: &state,
                context: &context,
            )
        }
        updateReadings(now: now, state: &state, context: &context)
        context.markLane(location.lane)
    }

    private static func handleDidPresent(
        id: UUID,
        mountID: UUID,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard state.mountID == mountID,
            let location = slotLocation(for: id, in: state),
            var laneState = state.lanes[location.lane],
            var entries = laneState.slots[location.slotID],
            entries[location.index].isInstalled,
            entries[location.index].phase == .presenting
        else { return }

        entries[location.index].phase = .presented
        laneState.slots[location.slotID] = entries
        state.lanes[location.lane] = laneState
        context.effects.append(.publishPhase(id: id, phase: .presented))
        updateReadings(now: now, state: &state, context: &context)
        context.markLane(location.lane)
    }

    private static func handleDidRemove(
        id: UUID,
        mountID: UUID,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard state.mountID == mountID,
            let location = slotLocation(for: id, in: state),
            let entries = state.lanes[location.lane]?.slots[location.slotID],
            case .dismissing(let reason) = entries[location.index].phase
        else { return }

        removeEntry(id: id, lane: location.lane, reason: reason, now: now, state: &state, context: &context)
        admitLane(location.lane, now: now, state: &state, context: &context)
    }

    private static func handleRequestDismiss(
        id: UUID,
        reason: OverlayCloseReason,
        disablesAnimations: Bool,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        if let lane = laneContainingWaiting(id, in: state), var laneState = state.lanes[lane] {
            _ = dequeue(id, from: &laneState, finishing: reason.endReason, context: &context)
            state.lanes[lane] = laneState.isEmpty ? nil : laneState
            context.markLane(lane)
            admitLane(lane, now: now, state: &state, context: &context)
            return
        }

        guard let location = slotLocation(for: id, in: state),
            var laneState = state.lanes[location.lane],
            var entries = laneState.slots[location.slotID],
            entries[location.index].phase.isLive
        else { return }

        var entry = entries[location.index]
        if reason.allowsVeto, entry.request.hasCloseVeto {
            guard !entry.phase.is(\.awaitingCloseVeto) else { return }
            entry.phase = .awaitingCloseVeto(reason)
            entry.timeoutDeadline = nil
            entries[location.index] = entry
            laneState.slots[location.slotID] = entries
            state.lanes[location.lane] = laneState
            context.effects.append(.publishPhase(id: id, phase: .awaitingCloseVeto(reason)))
            context.effects.append(.evaluateCloseVeto(id: id, reason: reason))
            context.markLane(location.lane)
            return
        }

        beginDeparture(
            id: id,
            lane: location.lane,
            reason: reason.endReason,
            disablesAnimations: disablesAnimations,
            now: now,
            state: &state,
            context: &context,
        )
        admitLane(location.lane, now: now, state: &state, context: &context)
    }

    private static func handleDismissUnlessBeingReplaced(
        id: UUID,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard let location = slotLocation(for: id, in: state),
            let laneState = state.lanes[location.lane],
            laneState.replacements[id] == nil
        else { return }
        handleRequestDismiss(id: id, reason: .programmatic, disablesAnimations: false, now: now, state: &state, context: &context)
    }

    private static func handleDismissAll(
        lane targetLane: OverlayLane?,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        let targets = targetLane.map { single in [single] } ?? Array(state.lanes.keys)
        for lane in targets {
            guard var laneState = state.lanes[lane] else { continue }
            let pendingIDs = laneState.waiting.keys
            for id in pendingIDs {
                _ = dequeue(id, from: &laneState, finishing: .dismissed, context: &context)
            }
            state.lanes[lane] = laneState.isEmpty ? nil : laneState
            let liveIDs = laneState.slots.values.joined().filter(\.phase.isLive).map(\.id)
            for id in liveIDs {
                beginDeparture(id: id, lane: lane, reason: .dismissed, disablesAnimations: false, now: now, state: &state, context: &context)
            }
            admitLane(lane, now: now, state: &state, context: &context)
            context.markLane(lane)
        }
    }

    private static func handleEscapePressed(
        mountID: UUID,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard state.mountID == mountID,
            state.acceptsInput,
            let top = state.topInteractiveEntry,
            top.request.allowsInteractiveDismissal,
            let location = slotLocation(for: top.id, in: state),
            var laneState = state.lanes[location.lane],
            var entries = laneState.slots[location.slotID]
        else { return }

        var entry = entries[location.index]
        if entry.request.requiresTwoStageEscape, !entry.isEscapeArmed {
            entry.isEscapeArmed = true
            entries[location.index] = entry
            laneState.slots[location.slotID] = entries
            state.lanes[location.lane] = laneState
            context.markLane(location.lane)
            return
        }

        handleRequestDismiss(
            id: top.id,
            reason: .escape,
            disablesAnimations: false,
            now: now,
            state: &state,
            context: &context,
        )
    }

    private static func handleDisarmEscape(
        id: UUID,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard let location = slotLocation(for: id, in: state),
            var laneState = state.lanes[location.lane],
            var entries = laneState.slots[location.slotID],
            entries[location.index].isEscapeArmed
        else { return }
        entries[location.index].isEscapeArmed = false
        laneState.slots[location.slotID] = entries
        state.lanes[location.lane] = laneState
        context.markLane(location.lane)
    }

    private static func handleCloseVetoResolved(
        id: UUID,
        reason: OverlayCloseReason,
        decision: OverlayCloseDecision,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard let location = slotLocation(for: id, in: state),
            var laneState = state.lanes[location.lane],
            var entries = laneState.slots[location.slotID],
            entries[location.index].phase == .awaitingCloseVeto(reason)
        else { return }

        switch decision {
            case .allow:
                beginDeparture(
                    id: id,
                    lane: location.lane,
                    reason: reason.endReason,
                    disablesAnimations: false,
                    now: now,
                    state: &state,
                    context: &context,
                )
                admitLane(location.lane, now: now, state: &state, context: &context)
            case .refuse:
                let restored: OverlayLifecyclePhase = entries[location.index].isInstalled ? .presented : .presenting
                entries[location.index].phase = restored
                entries[location.index].isEscapeArmed = false
                laneState.slots[location.slotID] = entries
                state.lanes[location.lane] = laneState
                context.effects.append(.publishPhase(id: id, phase: restored))
                updateReadings(now: now, state: &state, context: &context)
                context.markLane(location.lane)
        }
    }

    private static func handleHoverChanged(
        id: UUID,
        isHovered: Bool,
        mountID: UUID,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        let modal = state.currentModal
        guard state.mountID == mountID,
            let location = slotLocation(for: id, in: state),
            var laneState = state.lanes[location.lane],
            var entries = laneState.slots[location.slotID],
            entries[location.index].isInstalled,
            entries[location.index].phase.isLive,
            entries[location.index].isHovered != isHovered,
            !isHovered || (state.acceptsInput && (modal == nil || modal?.id == id))
        else { return }

        entries[location.index].isHovered = isHovered
        laneState.slots[location.slotID] = entries
        state.lanes[location.lane] = laneState
        updateReadings(now: now, state: &state, context: &context)
    }

    private static func handleReadingHeldChanged(
        id: UUID,
        isHeld: Bool,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard let location = slotLocation(for: id, in: state),
            var laneState = state.lanes[location.lane],
            var entries = laneState.slots[location.slotID],
            entries[location.index].phase.isLive,
            entries[location.index].request.timeout != nil,
            entries[location.index].isReadingHeld != isHeld
        else { return }

        entries[location.index].isReadingHeld = isHeld
        laneState.slots[location.slotID] = entries
        state.lanes[location.lane] = laneState
        updateReadings(now: now, state: &state, context: &context)
    }

    private static func handleWakeup(
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        let expiredIDs: [(UUID, OverlayLane)] = state.lanes.flatMap { lane, laneState in
            laneState.slots.values.joined().compactMap { entry in
                guard entry.phase == .presented, let deadline = entry.timeoutDeadline, deadline <= now else { return nil }
                return (entry.id, lane)
            }
        }
        for (id, lane) in expiredIDs {
            beginDeparture(id: id, lane: lane, reason: .timedOut, disablesAnimations: false, now: now, state: &state, context: &context)
        }

        for lane in Array(state.lanes.keys) {
            if let refill = state.lanes[lane]?.refillUntil, refill <= now {
                state.lanes[lane]?.refillUntil = nil
            }
            admitLane(lane, now: now, state: &state, context: &context)
        }
        updateReadings(now: now, state: &state, context: &context)
    }

    // --- [MOUNT]

    private static func handleAttach(
        mountID: UUID,
        isActive: Bool,
        clickThrough: Bool,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard state.mountID == nil, !state.isInvalidated else { return }
        state.mountID = mountID
        state.activationID = isActive ? UUID() : nil
        state.clickThrough = clickThrough
        context.markCanvas()
        refreshAllLanes(now: now, state: &state, context: &context)
    }

    private static func handleSetActive(
        isActive: Bool,
        clickThrough: Bool,
        mountID: UUID,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard !state.isInvalidated,
            state.mountID == mountID,
            state.isPresentationActive != isActive || state.clickThrough != clickThrough
        else { return }

        state.clickThrough = clickThrough
        if state.isPresentationActive != isActive {
            state.activationID = isActive ? UUID() : nil
            if !isActive {
                disarmAllEscapes(state: &state)
                settleDepartures(now: now, state: &state, context: &context)
            }
        }
        context.markCanvas()
        refreshAllLanes(now: now, state: &state, context: &context)
    }

    private static func handleDetach(
        mountID: UUID,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard state.mountID == mountID else { return }
        state.mountID = nil
        state.activationID = nil
        for lane in Array(state.lanes.keys) {
            guard var laneState = state.lanes[lane] else { continue }
            for slotID in Array(laneState.slots.keys) {
                guard var entries = laneState.slots[slotID] else { continue }
                for index in entries.indices {
                    if entries[index].request.backend == .inWindow, entries[index].isInstalled {
                        entries[index].installation = .detached
                    }
                    entries[index].isHovered = false
                    entries[index].isEscapeArmed = false
                }
                laneState.slots[slotID] = entries
            }
            state.lanes[lane] = laneState
        }
        settleDepartures(now: now, state: &state, context: &context)
        context.markCanvas()
        refreshAllLanes(now: now, state: &state, context: &context)
    }

    // --- [ADMISSION]

    private static func admitLane(
        _ lane: OverlayLane,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard state.isEffectivelyActive else { return }
        guard var laneState = state.lanes[lane] else { return }
        let policy = laneState.activeQueuePolicy(fallback: state.defaultQueue ?? lane.defaultQueue)
        let leaseFloor = state.highestLeasePriority(in: lane)

        while true {
            let canAdmit = laneState.occupiedSlotCount(policy: policy) < policy.capacity && laneState.refillUntil == nil
            let candidates: [OverlayRequestState] =
                if canAdmit {
                    Array(laneState.waiting.values)
                } else if policy.preemptsLowerPriority {
                    Array(laneState.waiting.values)
                } else {
                    laneState.replacements.values.compactMap { waitingID in laneState.waiting[waitingID] }
                }

            let eligible =
                candidates
                .filter { request in
                    guard request.eligibleAt <= now else { return false }
                    if let leaseFloor, request.priority < leaseFloor { return false }
                    return true
                }
                .sorted { lhs, rhs in lhs.isOrderedBefore(rhs, order: policy.displayOrder) }

            guard let next = eligible.first else { break }

            let isReplacement = next.replacement != nil
            if !isReplacement, !canAdmit {
                if policy.preemptsLowerPriority,
                    let victim = lowestPriorityActiveEntry(in: laneState),
                    next.priority > victim.request.priority
                {
                    state.lanes[lane] = laneState
                    beginDeparture(id: victim.id, lane: lane, reason: .replaced, disablesAnimations: false, now: now, state: &state, context: &context)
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
                _ = dequeue(next.id, from: &laneState, finishing: .replacementUnavailable, context: &context)
                state.lanes[lane] = laneState
                context.markLane(lane)
                continue
            }

            _ = dequeue(next.id, from: &laneState, finishing: nil, context: &context)
            let initialPhase: OverlayLifecyclePhase = next.backend == .inWindow ? .presenting : .presented
            let entry = OverlaySlotEntry(request: next, phase: initialPhase)
            laneState.slots[slotID] = existing + [entry]
            if existing.isEmpty,
                next.refillDelay > .zero || state.defaultRefillDelay > .zero,
                laneState.waiting.count > laneState.replacements.count
            {
                let delay = max(next.refillDelay, state.defaultRefillDelay)
                laneState.refillUntil = now.advanced(by: delay)
            }
            state.lanes[lane] = laneState

            if let predecessor = existing.last, predecessor.installation == .pending {
                beginDeparture(
                    id: predecessor.id,
                    lane: lane,
                    reason: .replaced,
                    disablesAnimations: entry.entranceDisablesAnimations,
                    now: now,
                    state: &state,
                    context: &context,
                )
            }

            context.effects.append(.publishPhase(id: entry.id, phase: .presenting))
            context.markLane(lane)
            if entry.request.backend != .inWindow {
                context.effects.append(.presentBackend(id: entry.id, backend: entry.request.backend, placement: entry.request.placement))
                context.effects.append(.publishPhase(id: entry.id, phase: .presented))
                updateReadings(now: now, state: &state, context: &context)
            }
            guard let refreshed = state.lanes[lane] else { break }
            laneState = refreshed
        }
        state.lanes[lane] = laneState.isEmpty ? nil : laneState
    }

    private static func preemptLowerPriorityForLease(
        lane: OverlayLane,
        priority: Int,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard let laneState = state.lanes[lane] else { return }
        let victims = laneState.slots.values.joined().filter { entry in
            entry.phase.isLive && entry.request.priority < priority
        }
        for victim in victims {
            beginDeparture(id: victim.id, lane: lane, reason: .replaced, disablesAnimations: false, now: now, state: &state, context: &context)
        }
    }

    // --- [DEPARTURE]

    private static func beginDeparture(
        id: UUID,
        lane: OverlayLane,
        reason: OverlayEndReason,
        disablesAnimations: Bool,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard var laneState = state.lanes[lane],
            let slotIndex = laneState.slots.first(where: { slot in slot.value.contains { entry in entry.id == id } }),
            let entryIndex = slotIndex.value.firstIndex(where: { entry in entry.id == id })
        else { return }

        var entries = slotIndex.value
        var entry = entries[entryIndex]
        guard entry.phase.isLive else { return }

        if let successorID = laneState.replacements[id], let replacement = laneState.waiting[successorID]?.replacement {
            switch replacement {
                case .preferred:
                    let predecessorID = entries.prefix(entryIndex).last(where: { candidate in candidate.phase.isLive })?.id
                    laneState.waiting[successorID]?.replacement = predecessorID.map { replacement.retargeted(to: $0) }
                    laneState.replacements[id] = nil
                    if let predecessorID {
                        laneState.replacements[predecessorID] = successorID
                    }
                case .required:
                    _ = dequeue(successorID, from: &laneState, finishing: .replacementUnavailable, context: &context)
            }
        }

        entry.isReadingHeld = false
        entry.isEscapeArmed = false
        entry.timeoutDeadline = nil
        entry.exitDisablesAnimations = disablesAnimations
        entries[entryIndex] = entry
        laneState.slots[slotIndex.key] = entries
        state.lanes[lane] = laneState

        if state.isPresentationActive, entry.isInstalled, entry.request.backend == .inWindow {
            entries[entryIndex].phase = .dismissing(reason)
            laneState.slots[slotIndex.key] = entries
            state.lanes[lane] = laneState
            context.effects.append(.publishPhase(id: id, phase: .dismissing(reason)))
            context.markLane(lane)
        } else {
            if entry.request.backend != .inWindow {
                context.effects.append(.dismissBackend(id: id, animated: !disablesAnimations))
            }
            removeEntry(id: id, lane: lane, reason: reason, now: now, state: &state, context: &context)
        }
    }

    private static func removeEntry(
        id: UUID,
        lane: OverlayLane,
        reason: OverlayEndReason,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        guard var laneState = state.lanes[lane],
            let slotEntry = laneState.slots.first(where: { slot in slot.value.contains { entry in entry.id == id } }),
            let removed = slotEntry.value.first(where: { entry in entry.id == id })
        else { return }

        let policy = laneState.activeQueuePolicy(fallback: state.defaultQueue ?? lane.defaultQueue)
        let wasFull = laneState.occupiedSlotCount(policy: policy) >= policy.capacity
        let affectsBackdrop = slotEntry.value.contains { entry in entry.isInstalled && entry.request.interaction.isModal }
        let previousBackdrop = affectsBackdrop ? state.currentBackdropOwner?.id : nil

        let remaining = slotEntry.value.filter { entry in entry.id != id }
        laneState.slots[slotEntry.key] = remaining.isEmpty ? nil : remaining
        if remaining.isEmpty, wasFull,
            removed.request.refillDelay > .zero || state.defaultRefillDelay > .zero,
            laneState.waiting.count > laneState.replacements.count
        {
            let delay = max(removed.request.refillDelay, state.defaultRefillDelay)
            laneState.refillUntil = now.advanced(by: delay)
        }
        state.lanes[lane] = laneState.isEmpty ? nil : laneState

        if affectsBackdrop, state.currentBackdropOwner?.id != previousBackdrop {
            state.backdropDisablesAnimations = removed.exitDisablesAnimations
        }
        context.effects.append(.publishPhase(id: id, phase: .finished(reason)))
        context.effects.append(.resolveHandle(id: id, outcome: reason))
        context.markLane(lane)
    }

    private static func settleDepartures(
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        for lane in Array(state.lanes.keys) {
            guard let laneState = state.lanes[lane] else { continue }
            for entry in laneState.slots.values.joined() {
                if case .dismissing(let reason) = entry.phase {
                    removeEntry(id: entry.id, lane: lane, reason: reason, now: now, state: &state, context: &context)
                }
            }
        }
    }

    private static func retireAll(
        reason: OverlayEndReason,
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        state.activationID = nil
        state.leases.removeAll()
        for lane in Array(state.lanes.keys) {
            guard var laneState = state.lanes[lane] else { continue }
            let waitingRequests = laneState.waiting.values.sorted { lhs, rhs in lhs.position < rhs.position }
            for request in waitingRequests {
                _ = dequeue(request.id, from: &laneState, finishing: reason, context: &context)
            }
            let slottedEntries = Array(laneState.slots.values.joined())
            laneState.slots.removeAll()
            laneState.refillUntil = nil
            state.lanes[lane] = nil
            for entry in slottedEntries {
                let resolved: OverlayEndReason =
                    if case .dismissing(let departingReason) = entry.phase {
                        departingReason
                    } else {
                        reason
                    }
                if entry.request.backend != .inWindow {
                    context.effects.append(.dismissBackend(id: entry.id, animated: false))
                }
                context.effects.append(.publishPhase(id: entry.id, phase: .finished(resolved)))
                context.effects.append(.resolveHandle(id: entry.id, outcome: resolved))
            }
            context.markLane(lane)
        }
        state.backdropDisablesAnimations = true
        updateReadings(now: now, state: &state, context: &context)
    }

    // --- [HELPERS]

    private static func refreshAllLanes(
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        for lane in Array(state.lanes.keys) {
            admitLane(lane, now: now, state: &state, context: &context)
        }
        updateReadings(now: now, state: &state, context: &context)
    }

    private static func updateReadings(
        now: OverlayInstant,
        state: inout OverlayReducerState,
        context: inout ReductionContext,
    ) {
        let modalID = state.currentModal?.id
        for lane in Array(state.lanes.keys) {
            guard var laneState = state.lanes[lane] else { continue }
            for slotID in Array(laneState.slots.keys) {
                guard var entries = laneState.slots[slotID] else { continue }
                for index in entries.indices where entries[index].phase.isLive {
                    var entry = entries[index]
                    let visible = state.isPresentationActive && entry.isInstalled && (modalID == nil || modalID == entry.id)
                    let accessible = visible && state.acceptsInput
                    if !accessible {
                        entry.isHovered = false
                        entry.isReadingHeld = false
                    }
                    let shouldRun =
                        visible
                        && (accessible || !entry.request.interaction.acceptsInput)
                        && !state.isSuspended
                        && !state.renderActivity.isPaused
                        && entry.phase == .presented
                        && !entry.isHovered
                        && !entry.isReadingHeld

                    if accessible, let announcement = entry.pendingAnnouncement {
                        entry.pendingAnnouncement = nil
                        context.effects.append(.postAnnouncement(announcement))
                    }
                    if shouldRun, let remaining = entry.remainingTimeout {
                        if entry.timeoutDeadline == nil {
                            entry.timeoutDeadline = now.advanced(by: remaining)
                        }
                    } else if let deadline = entry.timeoutDeadline {
                        entry.remainingTimeout = max(.zero, now.duration(to: deadline))
                        entry.timeoutDeadline = nil
                    }
                    entries[index] = entry
                }
                laneState.slots[slotID] = entries
            }
            state.lanes[lane] = laneState
        }
    }

    private static func disarmAllEscapes(state: inout OverlayReducerState) {
        for lane in Array(state.lanes.keys) {
            guard var laneState = state.lanes[lane] else { continue }
            for slotID in Array(laneState.slots.keys) {
                guard var entries = laneState.slots[slotID] else { continue }
                for index in entries.indices {
                    entries[index].isEscapeArmed = false
                }
                laneState.slots[slotID] = entries
            }
            state.lanes[lane] = laneState
        }
    }

    private static func canReplace(_ id: UUID, in state: OverlayReducerState) -> Bool {
        if state.waitingRequest(id: id) != nil { return true }
        return state.lanes.values.contains { lane in
            lane.slots.values.contains { entries in
                entries.last?.id == id && entries.last?.phase.isLive == true
            }
        }
    }

    private static func reservedSlot(
        for id: UUID,
        in laneState: OverlayLaneState,
    ) -> (slotID: UUID, existing: [OverlaySlotEntry])? {
        laneState.slots
            .first { slot in slot.value.last?.id == id && slot.value.last?.phase.isLive == true }
            .map { pair in (pair.key, pair.value) }
    }

    private static func lowestPriorityActiveEntry(in laneState: OverlayLaneState) -> OverlaySlotEntry? {
        laneState.slots.values.joined()
            .filter(\.phase.isLive)
            .min { lhs, rhs in
                (lhs.request.priority, rhs.request.position) < (rhs.request.priority, lhs.request.position)
            }
    }

    @discardableResult
    private static func dequeue(
        _ id: UUID,
        from laneState: inout OverlayLaneState,
        finishing reason: OverlayEndReason?,
        context: inout ReductionContext,
    ) -> OverlayRequestState? {
        guard let request = laneState.waiting.removeValue(forKey: id) else { return nil }
        if let targetID = request.replacement?.targetID, laneState.replacements[targetID] == id {
            laneState.replacements[targetID] = nil
        }
        if let reason {
            context.effects.append(.publishPhase(id: id, phase: .finished(reason)))
            context.effects.append(.resolveHandle(id: id, outcome: reason))
        }
        return request
    }

    private static func laneContainingWaiting(_ id: UUID, in state: OverlayReducerState) -> OverlayLane? {
        state.lanes.first { pair in pair.value.waiting[id] != nil }?.key
    }

    private static func slotLocation(
        for id: UUID,
        in state: OverlayReducerState,
    ) -> (lane: OverlayLane, slotID: UUID, index: Int)? {
        for (lane, laneState) in state.lanes {
            for (slotID, entries) in laneState.slots {
                if let index = entries.firstIndex(where: { entry in entry.id == id }) {
                    return (lane, slotID, index)
                }
            }
        }
        return nil
    }

    private static func nextWakeupDeadline(in state: OverlayReducerState) -> OverlayInstant? {
        let timeoutDeadlines = state.lanes.values
            .flatMap { lane in lane.slots.values.joined() }
            .compactMap(\.timeoutDeadline)
        guard state.isEffectivelyActive else {
            return timeoutDeadlines.min()
        }
        let waitingDeadlines = state.lanes.values
            .flatMap(\.waiting.values)
            .map(\.eligibleAt)
        let refillDeadlines = state.lanes.values.compactMap(\.refillUntil)
        return [timeoutDeadlines, waitingDeadlines, refillDeadlines].joined().min()
    }
}
