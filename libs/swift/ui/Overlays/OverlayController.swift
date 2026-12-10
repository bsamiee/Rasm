import Accessibility
public import Appearance
public import CasePaths
import Concurrency
public import Foundation
public import Motion
import Observation
import OrderedCollections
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
    public internal(set) var phase: OverlayLifecyclePhase
    public internal(set) var isEscapeArmed = false

    @ObservationIgnored private let onDismiss: @MainActor () -> Void
    @ObservationIgnored private let onDismissUnlessBeingReplaced: @MainActor () -> Void
    @ObservationIgnored private let onReadingHeld: @MainActor (Bool) -> Void

    init(
        id: UUID,
        lane: OverlayLane,
        placement: OverlayPlacement,
        allowsInteractiveDismissal: Bool,
        requiresTwoStageEscape: Bool,
        phase: OverlayLifecyclePhase,
        onDismiss: @escaping @MainActor () -> Void,
        onDismissUnlessBeingReplaced: @escaping @MainActor () -> Void,
        onReadingHeld: @escaping @MainActor (Bool) -> Void,
    ) {
        self.id = id
        self.lane = lane
        self.placement = placement
        self.allowsInteractiveDismissal = allowsInteractiveDismissal
        self.requiresTwoStageEscape = requiresTwoStageEscape
        self.phase = phase
        self.onDismiss = onDismiss
        self.onDismissUnlessBeingReplaced = onDismissUnlessBeingReplaced
        self.onReadingHeld = onReadingHeld
    }

    public func dismiss() {
        onDismiss()
    }

    public func dismissUnlessBeingReplaced() {
        onDismissUnlessBeingReplaced()
    }

    public func setReadingHeld(_ held: Bool) {
        onReadingHeld(held)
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
                case .presented:
                    _ = presentation.resolve(.presented)
                case .dismissing(let reason):
                    _ = presentation.resolve(.endedBeforePresentation(.ended(reason)))
                case .finished(let reason):
                    let outcome = resolvedOutcome ?? .ended(reason)
                    _ = presentation.resolve(.endedBeforePresentation(outcome))
                    _ = finish.resolve(outcome)
                case .queued, .presenting, .awaitingCloseVeto:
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
        if case .finished = committedState {
            _ = presentation.resolve(.endedBeforePresentation(outcome))
            _ = finish.resolve(outcome)
        } else {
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

public struct SurfaceLease: ~Copyable {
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
        if !isReleased {
            isReleased = true
            releaseAction(id)
        }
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
    // --- [STATE]

    public let clock: OverlayClock
    public var windowSpaceBinder: WindowSpaceBinder

    @ObservationIgnored private var reducerState: OverlayReducerState
    @ObservationIgnored private var entries: [UUID: OverlayEntry] = [:]
    @ObservationIgnored private var contexts: [UUID: OverlayPresentationContext] = [:]
    @ObservationIgnored private var phasePublishers: [UUID: @MainActor (OverlayLifecyclePhase) -> Void] = [:]
    @ObservationIgnored private var outcomeResolvers: [UUID: @MainActor (OverlayEndReason) -> Void] = [:]
    @ObservationIgnored private var panels: [UUID: SurfacePanel<OverlayEntryHostView>] = [:]
    @ObservationIgnored private var laneRegistrars: [OverlayLane: ObservationRegistrar] = [:]
    @ObservationIgnored private var canvasVersion: UInt64 = 0
    @ObservationIgnored private var laneVersion: UInt64 = 0
    @ObservationIgnored private var wakeup: (deadline: OverlayInstant, task: Task<Void, Never>)?
    @ObservationIgnored private var sleepGateTask: Task<Void, Never>?
    @ObservationIgnored private var vetoTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let broadcast = OverlayEventBroadcast()

    public init(
        defaultQueue: OverlayQueue? = nil,
        refillDelay: Duration = .zero,
        clock: OverlayClock = .continuous,
        windowSpaceBinder: @escaping WindowSpaceBinder = { _ in },
    ) {
        self.clock = clock
        self.windowSpaceBinder = windowSpaceBinder
        self.reducerState = OverlayReducerState(defaultQueue: defaultQueue, defaultRefillDelay: refillDelay)
    }

    isolated deinit {
        sleepGateTask?.cancel()
        wakeup?.task.cancel()
        for task in vetoTasks.values { task.cancel() }
        vetoTasks.removeAll()
        for panel in panels.values {
            panel.onDismiss = nil
            panel.dismiss(reason: .programmatic, animated: false)
        }
        panels.removeAll()
        dispatch(.ownerReleased(now: clock.now))
        broadcast.finishAll()
    }

    // --- [OBSERVATION]

    var mountID: UUID? {
        access(keyPath: \.canvasVersion)
        return reducerState.mountID
    }

    var activationID: UUID? {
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
        let owner = reducerState.currentBackdropOwner.flatMap { slot in entries[slot.id] }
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

    var activeBands: [OverlayBand] {
        access(keyPath: \.canvasVersion)
        return OverlayBand.allCases.filter { band in
            !entries(in: band).isEmpty || (band == .backdrop && reducerState.currentBackdropOwner != nil)
        }
    }

    func slots(in lane: OverlayLane) -> [OverlaySlotEntry] {
        laneRegistrar(for: lane).access(self, keyPath: \.laneVersion)
        return Array(reducerState.lanes[lane]?.slots.values.joined() ?? [])
    }

    func entries(in band: OverlayBand) -> [(slotID: UUID, entry: OverlayEntry, state: OverlaySlotEntry)] {
        access(keyPath: \.canvasVersion)
        return reducerState.lanes
            .flatMap { lane, laneState -> [(slotID: UUID, entry: OverlayEntry, state: OverlaySlotEntry)] in
                laneRegistrar(for: lane).access(self, keyPath: \.laneVersion)
                return laneState.slots.flatMap { slotID, slotEntries in
                    slotEntries.compactMap { slotEntry in
                        guard slotEntry.request.band == band,
                            slotEntry.request.backend == .inWindow,
                            let entry = entries[slotEntry.id]
                        else { return nil }
                        return (slotID, entry, slotEntry)
                    }
                }
            }
            .sorted { lhs, rhs in
                lhs.state.request.position < rhs.state.request.position
            }
    }

    func entry(for id: UUID) -> OverlayEntry? {
        entries[id]
    }

    func context(for id: UUID) -> OverlayPresentationContext? {
        contexts[id]
    }

    func slotEntry(for id: UUID) -> OverlaySlotEntry? {
        reducerState.entry(id: id)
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
        sleepGateTask?.cancel()
        sleepGateTask = nil
        dispatch(.invalidate(now: clock.now))
        broadcast.yield(.invalidated)
    }

    public func snapshot() -> OverlaySnapshot {
        reducerState.snapshot()
    }

    public func events() -> AsyncStream<OverlayControllerEvent> {
        broadcast.stream()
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
        return submit(descriptor, replacement: mode, refreshSource: nil, content: content)
    }

    @discardableResult
    public func present<Content: View>(
        _ descriptor: OverlayDescriptor<Void> = OverlayDescriptor(),
        replacing previous: OverlayHandle<Void>? = nil,
        @ContentBuilder content: @escaping @MainActor () -> Content,
    ) -> OverlayHandle<Void> {
        let mode: OverlayReplacementMode? = previous.map { target in .required(target.id) }
        return submit(descriptor, replacement: mode, refreshSource: nil) { _ in content() }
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
        broadcast.yield(.leaseAcquired(id: leaseID, lane: lane, priority: priority))
        return SurfaceLease(lane: lane, priority: priority, id: leaseID) { [weak self] id in
            self?.releaseLease(id: id, lane: lane)
        }
    }

    public func dismissAll(in lane: OverlayLane? = nil) {
        dispatch(.dismissAll(lane: lane, now: clock.now))
    }

    @discardableResult
    func submit<Output: Sendable, Content: View>(
        _ descriptor: OverlayDescriptor<Output>,
        replacement: OverlayReplacementMode?,
        refreshSource: (@MainActor (OverlayInstallation) -> OverlayRefreshResult)?,
        @ContentBuilder content: @escaping @MainActor (OverlayHandle<Output>) -> Content,
    ) -> OverlayHandle<Output> {
        let handle = OverlayHandle<Output>(lane: descriptor.lane, controller: self)
        let context = OverlayPresentationContext(
            id: handle.id,
            lane: descriptor.lane,
            placement: descriptor.layout.placement,
            allowsInteractiveDismissal: descriptor.allowsInteractiveDismissal,
            requiresTwoStageEscape: descriptor.requiresTwoStageEscape,
            phase: .queued,
            onDismiss: { [weak self] in self?.dismiss(id: handle.id, reason: .programmatic) },
            onDismissUnlessBeingReplaced: { [weak self] in self?.dismissUnlessBeingReplaced(id: handle.id) },
            onReadingHeld: { [weak self] held in self?.setReadingHeld(held, for: handle.id) },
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
            refreshSource: refreshSource,
            closeVeto: descriptor.closeVeto,
        ) {
            content(handle)
        }
        entries[handle.id] = entry
        contexts[handle.id] = context
        phasePublishers[handle.id] = { [weak handle, weak context] phase in
            handle?.applyPhase(phase)
            context?.phase = phase
        }
        outcomeResolvers[handle.id] = { [weak handle] reason in
            handle?.resolveOutcome(reason)
        }

        let request = OverlayRequestState(
            id: handle.id,
            lane: descriptor.lane,
            band: descriptor.band,
            backend: descriptor.backend,
            placement: descriptor.layout.placement,
            priority: descriptor.priority,
            queue: descriptor.queue,
            interaction: descriptor.interaction,
            debounceKey: descriptor.debounceKey,
            debounce: descriptor.debounce,
            refillDelay: descriptor.refillDelay,
            timeout: descriptor.timeout,
            allowsInteractiveDismissal: descriptor.allowsInteractiveDismissal,
            requiresTwoStageEscape: descriptor.requiresTwoStageEscape,
            hasCloseVeto: descriptor.closeVeto != nil,
            announcement: descriptor.announcement,
            replacement: replacement,
            hasRefreshSource: refreshSource != nil,
        )
        var submitRequest = request
        submitRequest.eligibleAt = OverlayInstant(offset: descriptor.delay)
        dispatch(.submit(submitRequest, now: clock.now))
        return handle
    }

    // --- [MOUNT_AND_CANVAS_EVENTS]

    func attach(_ mountID: UUID, active: Bool, clickThrough: Bool = false) {
        dispatch(.attach(mountID: mountID, isActive: active, clickThrough: clickThrough, now: clock.now))
        if reducerState.mountID == mountID {
            broadcast.yield(.attached(mountID: mountID))
        }
    }

    func setActive(_ active: Bool, clickThrough: Bool, mountID: UUID) {
        dispatch(.setActive(isActive: active, clickThrough: clickThrough, mountID: mountID, now: clock.now))
    }

    func detach(_ mountID: UUID) {
        let wasAttached = reducerState.mountID == mountID
        dispatch(.detach(mountID: mountID, now: clock.now))
        if wasAttached {
            broadcast.yield(.detached(mountID: mountID))
        }
    }

    func prepare(_ entry: OverlayEntry, mountID: UUID) -> Bool {
        guard reducerState.mountID == mountID,
            reducerState.activationID != nil,
            let slotEntry = reducerState.entry(id: entry.id),
            slotEntry.phase.isLive
        else { return false }
        if slotEntry.isInstalled { return true }
        guard let refreshSource = entry.refreshSource else { return true }
        let result = refreshSource(slotEntry.installation)
        dispatch(.refreshResolved(id: entry.id, result: result, now: clock.now))
        return result == .current(disablesAnimations: false) || result == .current(disablesAnimations: true)
    }

    func install(_ entry: OverlayEntry, mountID: UUID) {
        guard prepare(entry, mountID: mountID) else { return }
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
        syncEscapeArmedStates()
    }

    func disarmEscape(id: UUID) {
        dispatch(.disarmEscape(id: id))
        syncEscapeArmedStates()
    }

    func hover(_ isHovered: Bool, over entry: OverlayEntry, mountID: UUID) {
        dispatch(.hoverChanged(id: entry.id, isHovered: isHovered, mountID: mountID, now: clock.now))
    }

    func setReadingHeld(_ isHeld: Bool, for id: UUID) {
        dispatch(.readingHeldChanged(id: id, isHeld: isHeld, now: clock.now))
    }

    func sourceDidChange(for id: UUID) {
        dispatch(.sourceChanged(id: id, now: clock.now))
    }

    private func releaseLease(id: UUID, lane: OverlayLane) {
        dispatch(.releaseLease(id: id, now: clock.now))
        broadcast.yield(.leaseReleased(id: id, lane: lane))
    }

    // --- [EFFECT_RUNTIME]

    private func dispatch(_ event: OverlayEvent) {
        let effects = OverlayReducer.reduce(&reducerState, event: event)
        for effect in effects {
            switch effect {
                case .publishPhase(let id, let phase):
                    phasePublishers[id]?(phase)
                    if phase == .presented, let lane = entries[id]?.lane {
                        broadcast.yield(.presented(id: id, lane: lane))
                    }
                case .resolveHandle(let id, let outcome):
                    let lane = entries[id]?.lane
                    outcomeResolvers[id]?(outcome)
                    vetoTasks.removeValue(forKey: id)?.cancel()
                    entries.removeValue(forKey: id)
                    contexts.removeValue(forKey: id)
                    phasePublishers.removeValue(forKey: id)
                    outcomeResolvers.removeValue(forKey: id)
                    if let lane {
                        broadcast.yield(.finished(id: id, lane: lane, reason: outcome))
                    }
                case .publishLane(let lane):
                    laneVersion &+= 1
                    laneRegistrar(for: lane).withMutation(of: self, keyPath: \.laneVersion) {}
                case .publishCanvas:
                    canvasVersion &+= 1
                    withMutation(keyPath: \.canvasVersion) {}
                case .refreshSource(let id, let installation):
                    let result = entries[id]?.refreshSource?(installation) ?? .current(disablesAnimations: false)
                    dispatch(.refreshResolved(id: id, result: result, now: clock.now))
                case .presentBackend(let id, let backend, let placement):
                    presentPanelBackend(id: id, backend: backend, placement: placement)
                case .dismissBackend(let id, let animated):
                    if let panel = panels.removeValue(forKey: id) {
                        panel.onDismiss = nil
                        panel.dismiss(reason: .programmatic, animated: animated)
                    }
                case .postAnnouncement(let announcement):
                    AccessibilityNotification.Announcement(announcement).post()
                case .scheduleWakeup(let deadline):
                    scheduleWakeup(at: deadline)
                case .evaluateCloseVeto(let id, let reason):
                    startCloseVeto(id: id, reason: reason)
            }
        }
        syncEscapeArmedStates()
    }

    private func syncEscapeArmedStates() {
        for (id, context) in contexts {
            let armed = reducerState.entry(id: id)?.isEscapeArmed ?? false
            if context.isEscapeArmed != armed {
                context.isEscapeArmed = armed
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
                    do {
                        try await clock.sleep(until: target)
                        try Task.checkCancellation()
                        wakeup = nil
                        dispatch(.wakeupFired(now: clock.now))
                    } catch {}
                },
            )
        }
    }

    private func startCloseVeto(id: UUID, reason: OverlayCloseReason) {
        guard let veto = entries[id]?.closeVeto else {
            dispatch(.closeVetoResolved(id: id, reason: reason, decision: .allow, now: clock.now))
            return
        }
        vetoTasks[id]?.cancel()
        vetoTasks[id] = Task { @MainActor [weak self] in
            let decision = await veto(reason)
            guard !Task.isCancelled, let self else { return }
            vetoTasks.removeValue(forKey: id)
            dispatch(.closeVetoResolved(id: id, reason: reason, decision: decision, now: clock.now))
        }
    }

    private func presentPanelBackend(id: UUID, backend: OverlayBackend, placement: OverlayPlacement) {
        guard let entry = entries[id] else { return }
        panels.removeValue(forKey: id)?.dismiss(reason: .programmatic, animated: false)
        let (archetype, panelPlacement): (PanelArchetype, PanelPlacement) =
            switch backend {
                case .inWindow:
                    return
                case .panel(let archetype, let explicitPlacement):
                    (archetype, explicitPlacement ?? defaultPanelPlacement(for: placement))
                case .notch(let geometry, let bleed):
                    (.notch, .notch(geometry: geometry, bleed: bleed))
            }
        let panel = SurfacePanel(
            archetype: archetype,
            profileOverride: entry.panelProfileOverride,
            spaceBinder: windowSpaceBinder,
        ) {
            OverlayEntryHostView(entry: entry)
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
            dispatch(.requestDismiss(id: id, reason: closeReason, disablesAnimations: false, now: clock.now))
        }
        panels[id] = panel
        panel.show(at: panelPlacement, size: entry.layout.panelSize)
    }

    private func defaultPanelPlacement(for placement: OverlayPlacement) -> PanelPlacement {
        switch placement {
            case .center: .center()
            case .top: .screenEdge(edge: .top)
            case .bottom: .screenEdge(edge: .bottom)
            case .leading: .screenEdge(edge: .leading)
            case .trailing: .screenEdge(edge: .trailing)
            case .topLeading: .corner(horizontal: .leading, vertical: .top)
            case .topTrailing: .corner(horizontal: .trailing, vertical: .top)
            case .bottomLeading: .corner(horizontal: .leading, vertical: .bottom)
            case .bottomTrailing: .corner(horizontal: .trailing, vertical: .bottom)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct OverlayEntryHostView: View {
    let entry: OverlayEntry

    var body: some View {
        entry.renderedContent
            .environment(\.overlayContext, entry.context)
    }
}

private struct ConfirmDialogCard: View {
    let configuration: OverlayConfirmConfiguration
    let handle: OverlayHandle<Bool>

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(configuration.title)
                .font(.headline)
            if let message = configuration.message {
                Text(message)
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(configuration.cancelLabel, role: .cancel) {
                    handle.complete(false)
                }
                .keyboardShortcut(.cancelAction)
                Button(configuration.confirmLabel, role: configuration.isDestructive ? .destructive : nil) {
                    handle.complete(true)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 280, maxWidth: 420)
        .surface(.panel)
    }
}

private struct PromptDialogCard: View {
    let configuration: OverlayPromptConfiguration
    let handle: OverlayHandle<String>
    @State private var text: String

    init(configuration: OverlayPromptConfiguration, handle: OverlayHandle<String>) {
        self.configuration = configuration
        self.handle = handle
        _text = State(initialValue: configuration.initialText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(configuration.title)
                .font(.headline)
            if let message = configuration.message {
                Text(message)
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            TextField(
                text: $text,
                prompt: configuration.placeholder.map { label in Text(label) },
            ) {
                Text(configuration.title)
            }
            .textFieldStyle(.roundedBorder)
            .onSubmit {
                handle.complete(text)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(configuration.cancelLabel, role: .cancel) {
                    handle.dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(configuration.submitLabel) {
                    handle.complete(text)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 300, maxWidth: 440)
        .surface(.panel)
    }
}

private struct ChoiceDialogCard<Item: Identifiable & Sendable, Row: View>: View {
    let configuration: OverlayChoiceConfiguration<Item>
    let handle: OverlayHandle<Item>
    let row: @MainActor (Item) -> Row

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(configuration.title)
                .font(.headline)
                .padding(.horizontal, 8)
                .padding(.top, 8)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(configuration.items) { item in
                        Button {
                            handle.complete(item)
                        } label: {
                            row(item)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
            }
            .frame(maxHeight: 320)
        }
        .padding(.bottom, 8)
        .frame(minWidth: 280, maxWidth: 460)
        .surface(.panel)
    }
}

private struct OverlayHUDCard: View {
    let configuration: OverlayHUDConfiguration

    var body: some View {
        HStack(spacing: 10) {
            if let systemImage = configuration.systemImage {
                Image(systemName: systemImage)
                    .imageScale(.large)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(configuration.title)
                    .font(.headline)
                if let subtitle = configuration.subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .surface(.panel, in: Capsule())
    }
}
