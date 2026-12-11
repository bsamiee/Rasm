internal import Accessibility
public import AppKit
public import CasePaths
internal import Concurrency
public import Foundation
public import Motion
internal import Observation
internal import OrderedCollections
public import SwiftUI
private import Synchronization
public import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable
public enum OverlayPresentation<Output: Sendable>: Sendable {
    case presented
    case endedBeforePresentation(OverlayOutcome<Output>)
}

extension OverlayPresentation: Equatable where Output: Equatable {}

public enum OverlayControllerEvent: Equatable, Sendable {
    case attached(mountID: UUID)
    case detached(mountID: UUID)
    case presented(id: UUID, lane: OverlayLane)
    case finished(id: UUID, lane: OverlayLane, reason: OverlayEndReason)
    case vetoEvaluated(id: UUID, reason: OverlayCloseReason, decision: OverlayCloseDecision)
    case leaseAcquired(id: UUID, lane: OverlayLane, priority: Int)
    case leaseReleased(id: UUID, lane: OverlayLane)
    case invalidated
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class OverlayPresentationContext: Identifiable {
    public nonisolated let id: UUID
    public let lane: OverlayLane
    public let placement: OverlayPlacement
    public let allowsInteractiveDismissal: Bool
    public let requiresTwoStageEscape: Bool
    public let hasCloseVeto: Bool
    public internal(set) var phase: OverlayLifecyclePhase
    public internal(set) var isEscapeArmed = false

    @ObservationIgnored private let onDismiss: @MainActor (OverlayCloseReason) -> Void
    @ObservationIgnored private let onDismissUnlessBeingReplaced: @MainActor () -> Void
    @ObservationIgnored private let onReadingHeld: @MainActor (Bool) -> Void
    @ObservationIgnored private let onDisarmEscape: @MainActor () -> Void

    init(
        id: UUID,
        lane: OverlayLane,
        placement: OverlayPlacement,
        allowsInteractiveDismissal: Bool,
        requiresTwoStageEscape: Bool,
        hasCloseVeto: Bool,
        phase: OverlayLifecyclePhase,
        onDismiss: @escaping @MainActor (OverlayCloseReason) -> Void,
        onDismissUnlessBeingReplaced: @escaping @MainActor () -> Void,
        onReadingHeld: @escaping @MainActor (Bool) -> Void,
        onDisarmEscape: @escaping @MainActor () -> Void,
    ) {
        self.id = id
        self.lane = lane
        self.placement = placement
        self.allowsInteractiveDismissal = allowsInteractiveDismissal
        self.requiresTwoStageEscape = requiresTwoStageEscape
        self.hasCloseVeto = hasCloseVeto
        self.phase = phase
        self.onDismiss = onDismiss
        self.onDismissUnlessBeingReplaced = onDismissUnlessBeingReplaced
        self.onReadingHeld = onReadingHeld
        self.onDisarmEscape = onDisarmEscape
    }

    public func dismiss(reason: OverlayCloseReason = .programmatic) {
        onDismiss(reason)
    }

    public func dismissUnlessBeingReplaced() {
        onDismissUnlessBeingReplaced()
    }

    public func setReadingHeld(_ held: Bool) {
        onReadingHeld(held)
    }

    public func disarmEscape() {
        onDisarmEscape()
    }
}

@MainActor
@Observable
public final class OverlayHandle<Output: Sendable>: Identifiable {
    public nonisolated let id: UUID
    public let lane: OverlayLane

    public var state: OverlayLifecyclePhase {
        access(keyPath: \.state)
        return committedState
    }

    @ObservationIgnored fileprivate var committedState: OverlayLifecyclePhase = .queued {
        didSet {
            switch committedState {
                case .presenting:
                    if case .awaitingCloseVeto = oldValue { resolvedOutcome = nil }
                case .presented:
                    if case .awaitingCloseVeto = oldValue { resolvedOutcome = nil }
                    _ = presentation.resolve(.presented)
                case .dismissing(let reason):
                    let outcome = resolvedOutcome ?? .ended(reason)
                    _ = presentation.resolve(.endedBeforePresentation(outcome))
                case .finished(let reason):
                    let outcome = resolvedOutcome ?? .ended(reason)
                    _ = presentation.resolve(.endedBeforePresentation(outcome))
                    _ = finish.resolve(outcome)
                case .queued, .awaitingCloseVeto:
                    break
            }
        }
    }

    @ObservationIgnored private var resolvedOutcome: OverlayOutcome<Output>?
    @ObservationIgnored fileprivate weak var controller: OverlayController?
    @ObservationIgnored private let presentation = Deferred<OverlayPresentation<Output>>()
    @ObservationIgnored private let finish = Deferred<OverlayOutcome<Output>>()

    fileprivate init(lane: OverlayLane, controller: OverlayController, id: UUID = UUID()) {
        self.id = id
        self.lane = lane
        self.controller = controller
    }

    fileprivate func applyPhase(_ phase: OverlayLifecyclePhase) {
        guard committedState != phase else { return }
        committedState = phase
        withMutation(keyPath: \.state) {}
    }

    fileprivate func resolveOutcome(_ reason: OverlayEndReason) {
        let outcome = resolvedOutcome ?? .ended(reason)
        switch committedState {
            case .finished:
                _ = presentation.resolve(.endedBeforePresentation(outcome))
                _ = finish.resolve(outcome)
            case .queued, .presenting, .presented, .awaitingCloseVeto, .dismissing:
                committedState = .finished(reason)
                withMutation(keyPath: \.state) {}
        }
    }

    public func complete(_ output: Output) {
        if resolvedOutcome == nil {
            resolvedOutcome = .completed(output)
        }
        controller?.dismiss(id: id, reason: .programmatic)
    }

    public func dismiss() {
        controller?.dismiss(id: id, reason: .programmatic)
    }

    public func waitUntilPresented() async throws(CancellationError) -> OverlayPresentation<Output> {
        try await presentation.wait()
    }

    public func waitUntilFinished() async throws(CancellationError) -> OverlayOutcome<Output> {
        try await finish.wait()
    }
}

public struct SurfaceLease: ~Copyable, Sendable {
    public nonisolated let id: UUID
    public let lane: OverlayLane
    public let priority: Int
    private var isReleased = false
    private let releaseAction: @MainActor @Sendable (UUID) -> Void

    fileprivate init(
        lane: OverlayLane,
        priority: Int,
        id: UUID = UUID(),
        releaseAction: @escaping @MainActor @Sendable (UUID) -> Void,
    ) {
        self.id = id
        self.lane = lane
        self.priority = priority
        self.releaseAction = releaseAction
    }

    @MainActor
    public consuming func release() {
        guard !isReleased else { return }
        isReleased = true
        releaseAction(id)
    }

    deinit {
        guard !isReleased else { return }
        let leaseID = id
        let action = releaseAction
        Task { @MainActor in
            action(leaseID)
        }
    }
}

private final class OverlayEventBroadcast: Sendable {
    private let continuations = Mutex<[UUID: AsyncStream<OverlayControllerEvent>.Continuation]>([:])

    func stream() -> AsyncStream<OverlayControllerEvent> {
        AsyncStream { continuation in
            let id = UUID()
            continuations.withLock { held in held[id] = continuation }
            continuation.onTermination = { @Sendable _ in
                self.continuations.withLock { held in _ = held.removeValue(forKey: id) }
            }
        }
    }

    func yield(_ event: OverlayControllerEvent) {
        let active = continuations.withLock { held in Array(held.values) }
        for continuation in active {
            continuation.yield(event)
        }
    }

    func finishAll() {
        let active = continuations.withLock { held in
            exchange(&held, with: [:])
        }
        for continuation in active.values {
            continuation.finish()
        }
    }
}

@MainActor
@Observable
public final class OverlayController {
    // --- [TYPES]

    private struct Registration {
        let entry: OverlayEntry
        let publishPhase: @MainActor (OverlayLifecyclePhase) -> Void
        let resolveOutcome: @MainActor (OverlayEndReason) -> Void
    }

    // --- [STATE]

    public let clock: OverlayClock
    public var windowSpaceBinder: @MainActor @Sendable (NSWindow) -> Void
    public var panelHost: OverlayPanelHost

    @ObservationIgnored private var reducerState: OverlayReducerState
    @ObservationIgnored private var registrations: [UUID: Registration] = [:]
    @ObservationIgnored private var panels: [UUID: SurfacePanel<OverlayEntryHostView>] = [:]
    @ObservationIgnored private var laneRegistrars: [OverlayLane: ObservationRegistrar] = [:]
    @ObservationIgnored private var canvasVersion: UInt64 = 0
    @ObservationIgnored private var laneVersion: UInt64 = 0
    @ObservationIgnored private var wakeup: (deadline: OverlayInstant, task: Task<Void, Never>)?
    @ObservationIgnored private var sleepGateTask: Task<Void, Never>?
    @ObservationIgnored private var vetoTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingEvents: ArraySlice<OverlayEvent>?
    @ObservationIgnored private let broadcast = OverlayEventBroadcast()

    public init(
        defaultQueue: OverlayQueue? = nil,
        refillDelay: Duration = .zero,
        clock: OverlayClock = .continuous,
        windowSpaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        panelHost: OverlayPanelHost = .live,
    ) {
        self.clock = clock
        self.windowSpaceBinder = windowSpaceBinder
        self.panelHost = panelHost
        self.reducerState = OverlayReducerState(defaultQueue: defaultQueue, defaultRefillDelay: refillDelay)
    }

    isolated deinit {
        sleepGateTask?.cancel()
        wakeup?.task.cancel()
        for task in vetoTasks.values { task.cancel() }
        vetoTasks.removeAll()
        dispatch(.ownerReleased(now: clock.now))
        for panel in panels.values {
            panel.onDismiss = nil
            panel.dismiss(reason: .programmatic, animated: false)
        }
        panels.removeAll()
        broadcast.finishAll()
    }

    // --- [OBSERVATION]

    var mountID: UUID? {
        access(keyPath: \.canvasVersion)
        return reducerState.mountID
    }

    var activationID: UInt64? {
        access(keyPath: \.canvasVersion)
        return reducerState.activationID
    }

    var isWindowActive: Bool {
        access(keyPath: \.canvasVersion)
        return reducerState.acceptsInput
    }

    var renderActivity: RenderActivity {
        access(keyPath: \.canvasVersion)
        return reducerState.renderActivity
    }

    var backdropState: (owner: OverlayEntry?, disablesAnimations: Bool) {
        access(keyPath: \.canvasVersion)
        let owner = reducerState.currentBackdropOwner.flatMap { slot in registrations[slot.id]?.entry }
        return (owner, reducerState.backdropDisablesAnimations)
    }

    var modalEntryID: UUID? {
        access(keyPath: \.canvasVersion)
        return reducerState.currentModal?.id
    }

    var topEntryID: UUID? {
        access(keyPath: \.canvasVersion)
        return reducerState.topInteractiveEntry?.id
    }

    func slots(in lane: OverlayLane) -> [OverlaySlotEntry] {
        laneRegistrar(for: lane).access(self, keyPath: \.laneVersion)
        return reducerState.lanes[lane].map { laneState in Array(laneState.slots.values.joined()) } ?? []
    }

    func entries(in band: OverlayBand) -> [(slotID: UUID, entry: OverlayEntry, state: OverlaySlotEntry)] {
        access(keyPath: \.canvasVersion)
        return reducerState.lanes
            .flatMap { lane, laneState -> [(slotID: UUID, entry: OverlayEntry, state: OverlaySlotEntry)] in
                let bandMatches = laneState.slots.flatMap { slotID, slotEntries in
                    slotEntries.compactMap { slotEntry -> (slotID: UUID, entry: OverlayEntry, state: OverlaySlotEntry)? in
                        guard slotEntry.request.band == band,
                            slotEntry.request.backend == .inWindow,
                            let entry = registrations[slotEntry.id]?.entry
                        else { return nil }
                        return (slotID, entry, slotEntry)
                    }
                }
                if !bandMatches.isEmpty {
                    laneRegistrar(for: lane).access(self, keyPath: \.laneVersion)
                }
                return bandMatches
            }
            .sorted { lhs, rhs in
                lhs.state.request.position < rhs.state.request.position
            }
    }

    func entry(for id: UUID) -> OverlayEntry? {
        registrations[id]?.entry
    }

    func context(for id: UUID) -> OverlayPresentationContext? {
        registrations[id]?.entry.context
    }

    var canAttach: Bool {
        reducerState.mountID == nil && !reducerState.isInvalidated
    }

    private func laneRegistrar(for lane: OverlayLane) -> ObservationRegistrar {
        if let existing = laneRegistrars[lane] {
            return existing
        }
        let created = ObservationRegistrar()
        laneRegistrars[lane] = created
        return created
    }

    // --- [LIFECYCLE]

    public static func invalidate(_ controllers: [OverlayController]) {
        for controller in controllers {
            controller.invalidate()
        }
    }

    public func invalidate() {
        guard !reducerState.isInvalidated else { return }
        sleepGateTask?.cancel()
        sleepGateTask = nil
        dispatch(.invalidate(now: clock.now))
    }

    public func snapshot() -> OverlaySnapshot {
        reducerState.snapshot()
    }

    public func events() -> AsyncStream<OverlayControllerEvent> {
        reducerState.isInvalidated
            ? AsyncStream { continuation in continuation.finish() }
            : broadcast.stream()
    }

    public func setSuspended(_ suspended: Bool) {
        dispatch(.setSuspended(suspended, now: clock.now))
    }

    public func setRenderActivity(_ activity: RenderActivity) {
        dispatch(.setRenderActivity(activity, now: clock.now))
    }

    public func observeSleepGate(_ gate: SurfaceSleepGate) {
        sleepGateTask?.cancel()
        setRenderActivity(gate.activity)
        let stream = gate.activities()
        sleepGateTask = Task { @MainActor [weak self] in
            for await activity in stream {
                guard !Task.isCancelled, let self else { return }
                setRenderActivity(activity)
            }
        }
    }

    // --- [PRESENTATION]

    @discardableResult
    public func presentResult<Output: Sendable, Content: View>(
        _ descriptor: OverlayDescriptor<Output>,
        replacing previous: OverlayHandle<Output>? = nil,
        @ContentBuilder content: @escaping @MainActor (OverlayHandle<Output>) -> Content,
    ) -> OverlayHandle<Output> {
        let mode: OverlayReplacementMode? = previous.map { target in .required(target.id) }
        return submit(descriptor, replacement: mode, content: content)
    }

    @discardableResult
    public func present<Content: View>(
        _ descriptor: OverlayDescriptor<Void> = OverlayDescriptor(),
        replacing previous: OverlayHandle<Void>? = nil,
        @ContentBuilder content: @escaping @MainActor () -> Content,
    ) -> OverlayHandle<Void> {
        let mode: OverlayReplacementMode? = previous.map { target in .required(target.id) }
        return submit(descriptor, replacement: mode) { _ in content() }
    }

    public func presentValue<Output: Sendable, Content: View>(
        _ descriptor: OverlayDescriptor<Output>,
        replacing previous: OverlayHandle<Output>? = nil,
        @ContentBuilder content: @escaping @MainActor (OverlayHandle<Output>) -> Content,
    ) async throws(CancellationError) -> OverlayOutcome<Output> {
        let handle = presentResult(descriptor, replacing: previous, content: content)
        do throws(CancellationError) {
            return try await handle.waitUntilFinished()
        } catch {
            handle.dismiss()
            throw error
        }
    }

    public func confirm(_ configuration: OverlayConfirmConfiguration) async throws(CancellationError) -> Bool? {
        let descriptor = OverlayDescriptor<Bool>(
            lane: configuration.lane,
            interaction: .modal(),
            requiresTwoStageEscape: configuration.requiresTwoStageEscape,
            closeVeto: configuration.closeVeto,
        )
        let outcome = try await presentValue(descriptor) { handle in
            ConfirmDialogCard(configuration: configuration, handle: handle)
        }
        return outcome.value
    }

    public func prompt(_ configuration: OverlayPromptConfiguration) async throws(CancellationError) -> String? {
        let descriptor = OverlayDescriptor<String>(
            lane: configuration.lane,
            interaction: .modal(),
            requiresTwoStageEscape: configuration.requiresTwoStageEscape,
            closeVeto: configuration.closeVeto,
        )
        let outcome = try await presentValue(descriptor) { handle in
            PromptDialogCard(configuration: configuration, handle: handle)
        }
        return outcome.value
    }

    public func choose<Item: Identifiable & Sendable, Row: View>(
        _ configuration: OverlayChoiceConfiguration<Item>,
        @ContentBuilder row: @escaping @MainActor (Item) -> Row,
    ) async throws(CancellationError) -> Item? {
        let descriptor = OverlayDescriptor<Item>(
            lane: configuration.lane,
            interaction: .modal(),
        )
        let outcome = try await presentValue(descriptor) { handle in
            ChoiceDialogCard(configuration: configuration, handle: handle, row: row)
        }
        return outcome.value
    }

    @discardableResult
    public func presentHUD(_ configuration: OverlayHUDConfiguration) -> OverlayHandle<Void> {
        let descriptor = OverlayDescriptor<Void>(
            lane: configuration.lane,
            priority: configuration.priority,
            timeout: configuration.duration,
            interaction: .passive,
            allowsInteractiveDismissal: false,
        )
        return present(descriptor) {
            OverlayHUDCard(configuration: configuration)
        }
    }

    public func acquireSurfaceLease(lane: OverlayLane, priority: Int = 0) -> SurfaceLease {
        let leaseID = UUID()
        dispatch(.acquireLease(id: leaseID, lane: lane, priority: priority, now: clock.now))
        return SurfaceLease(lane: lane, priority: priority, id: leaseID) { [weak self] id in
            self?.releaseLease(id: id)
        }
    }

    public func dismissAll(in lane: OverlayLane? = nil) {
        dispatch(.dismissAll(lane: lane, now: clock.now))
    }

    @discardableResult
    private func submit<Output: Sendable, Content: View>(
        _ descriptor: OverlayDescriptor<Output>,
        replacement: OverlayReplacementMode?,
        @ContentBuilder content: @escaping @MainActor (OverlayHandle<Output>) -> Content,
    ) -> OverlayHandle<Output> {
        let handle = OverlayHandle<Output>(lane: descriptor.lane, controller: self)
        let context = OverlayPresentationContext(
            id: handle.id,
            lane: descriptor.lane,
            placement: descriptor.layout.placement,
            allowsInteractiveDismissal: descriptor.allowsInteractiveDismissal,
            requiresTwoStageEscape: descriptor.requiresTwoStageEscape,
            hasCloseVeto: descriptor.closeVeto != nil,
            phase: .queued,
            onDismiss: { [weak self] reason in self?.dismiss(id: handle.id, reason: reason) },
            onDismissUnlessBeingReplaced: { [weak self] in self?.dismissUnlessBeingReplaced(id: handle.id) },
            onReadingHeld: { [weak self] held in self?.setReadingHeld(held, for: handle.id) },
            onDisarmEscape: { [weak self] in self?.disarmEscape(id: handle.id) },
        )
        let entry = OverlayEntry(
            id: handle.id,
            lane: descriptor.lane,
            band: descriptor.band,
            backend: descriptor.backend,
            layout: descriptor.layout,
            transition: descriptor.transition,
            interaction: descriptor.interaction,
            gesture: descriptor.gesture,
            allowsInteractiveDismissal: descriptor.allowsInteractiveDismissal,
            requiresTwoStageEscape: descriptor.requiresTwoStageEscape,
            panelProfileOverride: descriptor.panelProfileOverride,
            context: context,
            closeVeto: descriptor.closeVeto,
        ) {
            content(handle)
        }
        registrations[handle.id] = Registration(
            entry: entry,
            publishPhase: { [weak handle, weak context] phase in
                handle?.applyPhase(phase)
                context?.phase = phase
            },
            resolveOutcome: { [weak handle] reason in
                handle?.resolveOutcome(reason)
            },
        )

        let request = OverlayRequestState(
            id: handle.id,
            lane: descriptor.lane,
            band: descriptor.band,
            backend: descriptor.backend,
            placement: descriptor.layout.placement,
            priority: descriptor.priority,
            queue: descriptor.queue,
            interaction: descriptor.interaction,
            delay: descriptor.delay,
            debounceKey: descriptor.debounceKey,
            debounce: descriptor.debounce,
            refillDelay: descriptor.refillDelay,
            timeout: descriptor.timeout,
            allowsInteractiveDismissal: descriptor.allowsInteractiveDismissal,
            requiresTwoStageEscape: descriptor.requiresTwoStageEscape,
            hasCloseVeto: descriptor.closeVeto != nil,
            announcement: descriptor.announcement,
            replacement: replacement,
        )
        dispatch(.submit(request, now: clock.now))
        return handle
    }

    // --- [MOUNT_AND_CANVAS_EVENTS]

    func attach(_ mountID: UUID, active: Bool, clickThrough: Bool = false) {
        dispatch(.attach(mountID: mountID, isActive: active, clickThrough: clickThrough, now: clock.now))
    }

    func setActive(_ active: Bool, clickThrough: Bool, mountID: UUID) {
        dispatch(.setActive(isActive: active, clickThrough: clickThrough, mountID: mountID, now: clock.now))
    }

    func detach(_ mountID: UUID) {
        dispatch(.detach(mountID: mountID, now: clock.now))
    }

    func canInstall(_ entry: OverlayEntry, mountID: UUID) -> Bool {
        reducerState.mountID == mountID
            && reducerState.activationID != nil
            && reducerState.entry(id: entry.id)?.phase.isLive == true
    }

    func install(_ entry: OverlayEntry, mountID: UUID) {
        guard canInstall(entry, mountID: mountID) else { return }
        dispatch(.install(id: entry.id, mountID: mountID, now: clock.now))
    }

    func didPresent(_ entry: OverlayEntry, mountID: UUID) {
        dispatch(.didPresent(id: entry.id, mountID: mountID, now: clock.now))
    }

    func didRemove(_ entry: OverlayEntry, mountID: UUID) {
        dispatch(.didRemove(id: entry.id, mountID: mountID, now: clock.now))
    }

    func dismiss(id: UUID, reason: OverlayCloseReason = .programmatic, disablesAnimations: Bool = false) {
        dispatch(.requestDismiss(id: id, reason: reason, disablesAnimations: disablesAnimations, now: clock.now))
    }

    func dismissUnlessBeingReplaced(id: UUID) {
        dispatch(.requestDismissUnlessBeingReplaced(id: id, now: clock.now))
    }

    func exit(_ entry: OverlayEntry, mountID: UUID, reason: OverlayCloseReason = .programmatic) {
        guard reducerState.mountID == mountID,
            reducerState.acceptsInput,
            entry.allowsInteractiveDismissal
        else { return }
        dismiss(id: entry.id, reason: reason)
    }

    func handleEscape(mountID: UUID) {
        dispatch(.escapePressed(mountID: mountID, now: clock.now))
    }

    func disarmEscape(id: UUID) {
        dispatch(.disarmEscape(id: id))
    }

    func hover(_ isHovered: Bool, over entry: OverlayEntry, mountID: UUID) {
        dispatch(.hoverChanged(id: entry.id, isHovered: isHovered, mountID: mountID, now: clock.now))
    }

    func setReadingHeld(_ isHeld: Bool, for id: UUID) {
        dispatch(.readingHeldChanged(id: id, isHeld: isHeld, now: clock.now))
    }

    private func releaseLease(id: UUID) {
        dispatch(.releaseLease(id: id, now: clock.now))
    }

    // --- [EFFECT_RUNTIME]

    private func dispatch(_ event: OverlayEvent) {
        if pendingEvents != nil {
            pendingEvents?.append(event)
            return
        }
        pendingEvents = [event]
        defer { pendingEvents = nil }
        while let next = pendingEvents?.popFirst() {
            let previousMount = reducerState.mountID
            let wasInvalidated = reducerState.isInvalidated
            let releasedLease: OverlayLeaseRecord? =
                switch next {
                    case .releaseLease(let id, _): reducerState.leases[id]
                    default: nil
                }
            let effects = OverlayReducer.reduce(&reducerState, event: next)
            perform(effects)
            switch next {
                case .attach(let id, _, _, _) where reducerState.mountID == id && previousMount != id:
                    broadcast.yield(.attached(mountID: id))
                case .detach(let id, _) where previousMount == id:
                    broadcast.yield(.detached(mountID: id))
                case .acquireLease(let id, let lane, let priority, _) where reducerState.leases[id] != nil:
                    broadcast.yield(.leaseAcquired(id: id, lane: lane, priority: priority))
                case .releaseLease:
                    if let releasedLease {
                        broadcast.yield(.leaseReleased(id: releasedLease.id, lane: releasedLease.lane))
                    }
                case .invalidate where !wasInvalidated:
                    broadcast.yield(.invalidated)
                    broadcast.finishAll()
                default:
                    break
            }
        }
    }

    private func perform(_ effects: [OverlayEffect]) {
        for effect in effects {
            switch effect {
                case .publishPhase(let id, let phase):
                    if case .dismissing = phase {
                        vetoTasks.removeValue(forKey: id)?.cancel()
                    }
                    let wasPresenting = registrations[id]?.entry.context.phase == .presenting
                    registrations[id]?.publishPhase(phase)
                    if phase == .presented, wasPresenting, let lane = registrations[id]?.entry.lane {
                        broadcast.yield(.presented(id: id, lane: lane))
                    }
                case .resolveHandle(let id, let outcome):
                    let registration = registrations.removeValue(forKey: id)
                    registration?.resolveOutcome(outcome)
                    vetoTasks.removeValue(forKey: id)?.cancel()
                    if let lane = registration?.entry.lane {
                        broadcast.yield(.finished(id: id, lane: lane, reason: outcome))
                    }
                case .publishLane(let lane):
                    laneVersion &+= 1
                    laneRegistrar(for: lane).withMutation(of: self, keyPath: \.laneVersion) {}
                case .publishCanvas:
                    canvasVersion &+= 1
                    withMutation(keyPath: \.canvasVersion) {}
                case .publishEscapeArmed(let id, let isArmed):
                    registrations[id]?.entry.context.isEscapeArmed = isArmed
                case .presentBackend(let id, let backend, let placement):
                    presentPanelBackend(id: id, backend: backend, placement: placement)
                case .dismissBackend(let id, let animated):
                    dismissPanelBackend(id: id, animated: animated)
                case .postAnnouncement(let announcement):
                    AccessibilityNotification.Announcement(announcement).post()
                case .announceEscapeArmed:
                    let prompt = AttributedString(localized: "Press Escape again to dismiss", bundle: .module)
                    AccessibilityNotification.Announcement(prompt).post()
                case .scheduleWakeup(let deadline):
                    scheduleWakeup(at: deadline)
                case .evaluateCloseVeto(let id, let reason):
                    startCloseVeto(id: id, reason: reason)
            }
        }
    }

    private func scheduleWakeup(at deadline: OverlayInstant?) {
        guard wakeup?.deadline != deadline else { return }
        wakeup?.task.cancel()
        wakeup = deadline.map { target in
            (
                target,
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do throws(CancellationError) {
                        try await clock.sleep(until: target)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, wakeup?.deadline == target else { return }
                    wakeup = nil
                    dispatch(.wakeupFired(now: clock.now))
                },
            )
        }
    }

    private func startCloseVeto(id: UUID, reason: OverlayCloseReason) {
        guard let veto = registrations[id]?.entry.closeVeto else {
            broadcast.yield(.vetoEvaluated(id: id, reason: reason, decision: .allow))
            dispatch(.closeVetoResolved(id: id, reason: reason, decision: .allow, now: clock.now))
            return
        }
        vetoTasks[id]?.cancel()
        vetoTasks[id] = Task { @MainActor [weak self] in
            let decision = await veto(reason)
            guard !Task.isCancelled, let self else { return }
            vetoTasks.removeValue(forKey: id)
            guard reducerState.entry(id: id)?.phase == .awaitingCloseVeto(reason) else { return }
            broadcast.yield(.vetoEvaluated(id: id, reason: reason, decision: decision))
            dispatch(.closeVetoResolved(id: id, reason: reason, decision: decision, now: clock.now))
        }
    }

    private func presentPanelBackend(id: UUID, backend: OverlayBackend, placement: OverlayPlacement) {
        guard let entry = registrations[id]?.entry else { return }
        let panelConfig: (PanelArchetype, PanelPlacement)? =
            switch backend {
                case .inWindow:
                    nil
                case .panel(let archetype, let explicitPlacement):
                    (archetype, explicitPlacement ?? placement.defaultPanelPlacement)
                case .notch(let geometry, let bleed):
                    (.notch, .notch(geometry: geometry, bleed: bleed))
            }
        guard let (archetype, panelPlacement) = panelConfig else { return }

        switch panelHost {
            case .headless(let onPresent, _):
                onPresent?(id, archetype, panelPlacement)
            case .live:
                if let existing = panels.removeValue(forKey: id) {
                    existing.onDismiss = nil
                    existing.dismiss(reason: .programmatic, animated: false)
                }
                var profile = entry.panelProfileOverride ?? archetype.profile
                if entry.panelProfileOverride == nil, !entry.allowsInteractiveDismissal {
                    profile.dismissal = PanelDismissalPolicy(dismissOnResignKey: false, dismissOnOutsideClick: false, dismissOnEscape: false)
                }
                let panel = SurfacePanel(
                    archetype: archetype,
                    profileOverride: profile,
                    spaceBinder: windowSpaceBinder,
                ) {
                    OverlayEntryHostView(entry: entry, controller: self)
                }
                panel.onDismiss = { [weak self] dismissReason in
                    guard let self else { return }
                    let closeReason: OverlayCloseReason =
                        switch dismissReason {
                            case .programmatic: .programmatic
                            case .resignedKey: .resignedKey
                            case .outsideClick: .outsideClick
                            case .escapeKey: .escape
                            case .closed: .invalidated
                        }
                    panels.removeValue(forKey: id)
                    if closeReason.isInteractive, !entry.allowsInteractiveDismissal {
                        presentPanelBackend(id: id, backend: backend, placement: placement)
                        return
                    }
                    dispatch(.requestDismiss(id: id, reason: closeReason, disablesAnimations: false, now: clock.now))
                }
                panels[id] = panel
                panel.show(at: panelPlacement, size: entry.layout.panelSize)
        }
    }

    private func dismissPanelBackend(id: UUID, animated: Bool) {
        switch panelHost {
            case .headless(_, let onDismiss):
                onDismiss?(id, animated)
            case .live:
                guard let panel = panels[id] else { return }
                panel.onDismiss = { [weak self, weak panel] _ in
                    guard let self, let panel, panels[id] === panel else { return }
                    panels.removeValue(forKey: id)
                }
                panel.dismiss(reason: .programmatic, animated: animated)
        }
    }
}
