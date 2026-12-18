internal import Accessibility
public import AppKit
public import CasePaths
internal import Concurrency
internal import ConcurrencyExtras
public import Foundation
internal import Observation
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum OverlayPresentation<Output: Sendable>: Sendable {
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

// --- [MODELS] --------------------------------------------------------------------------

@MainActor public struct OverlayGroup<Recipient: Hashable & Sendable> {
    // --- [SELECTION]

    public enum Selection: Equatable, Sendable {
        case all
        case only(Set<Recipient>)
        case allExcept(Set<Recipient>)

        fileprivate func contains(_ recipient: Recipient) -> Bool {
            switch self {
            case .all: true
            case .only(let ids): ids.contains(recipient)
            case .allExcept(let ids): !ids.contains(recipient)
            }
        }
    }

    // --- [RECIPIENTS]

    private let controllers: OrderedDictionary<Recipient, OverlayController>

    public init(_ recipients: some Sequence<Recipient>, makeController: @MainActor (Recipient) -> OverlayController = { _ in OverlayController() }) {
        let ids = OrderedSet(recipients)
        let controllers = ids.map { makeController($0) }
        precondition(Set(controllers.map(ObjectIdentifier.init)).count == controllers.count, "Each overlay recipient requires a separate controller")
        self.controllers = OrderedDictionary(uniqueKeysWithValues: zip(ids, controllers))
    }

    public subscript(_ recipient: Recipient) -> OverlayController? { controllers[recipient] }

    public func recipients(matching selection: Selection = .all) -> [(id: Recipient, controller: OverlayController)] {
        controllers.compactMap { id, controller in selection.contains(id) ? (id, controller) : nil }
    }

    @discardableResult public func present<Output: Sendable, Content: View>(
        _ descriptor: OverlayDescriptor<Output>, in selection: Selection = .all, @ContentBuilder content: @escaping @MainActor (Recipient, OverlayHandle<Output>) -> Content
    ) -> [(id: Recipient, handle: OverlayHandle<Output>)] { recipients(matching: selection).map { id, controller in (id, controller.presentResult(descriptor) { handle in content(id, handle) }) } }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable public final class OverlayPresentationContext: Identifiable {
    public nonisolated let id: UUID
    public let lane: OverlayLane
    public let placement: OverlayPlacement
    public let allowsInteractiveDismissal: Bool
    public let requiresTwoStageEscape: Bool
    public let hasCloseVeto: Bool
    public internal(set) var phase = OverlayLifecyclePhase.queued
    public internal(set) var isEscapeArmed = false
    var backdropProgress: Double = 1

    @ObservationIgnored private weak var controller: OverlayController?

    init<Output>(id: UUID, descriptor: OverlayDescriptor<Output>, controller: OverlayController) {
        self.id = id
        self.lane = descriptor.lane
        self.placement = descriptor.layout.placement
        self.allowsInteractiveDismissal = descriptor.allowsInteractiveDismissal
        self.requiresTwoStageEscape = descriptor.requiresTwoStageEscape
        self.hasCloseVeto = descriptor.closeVeto != nil
        self.controller = controller
    }

    func parentID(for controller: OverlayController?) -> UUID? { controller != nil && self.controller === controller ? id : nil }

    public func dismiss(reason: OverlayCloseReason = .programmatic) { controller?.dismiss(id: id, reason: reason) }

    public func dismissUnlessBeingReplaced() { controller?.dismissUnlessBeingReplaced(id: id) }

    public func setReadingHeld(_ held: Bool) { controller?.setReadingHeld(held, for: id) }

    public func disarmEscape() { controller?.disarmEscape(id: id) }
}

@MainActor @Observable public final class OverlayHandle<Output: Sendable>: Identifiable {
    public nonisolated let id: UUID
    public let lane: OverlayLane

    public var state: OverlayLifecyclePhase {
        access(keyPath: \.state)
        return phase
    }

    @ObservationIgnored private var phase = OverlayLifecyclePhase.queued
    @ObservationIgnored private var completed: Output?
    @ObservationIgnored private weak var controller: OverlayController?
    @ObservationIgnored private let presentation = Deferred<OverlayPresentation<Output>>()
    @ObservationIgnored private let finish = Deferred<OverlayOutcome<Output>>()

    fileprivate init(lane: OverlayLane, controller: OverlayController) {
        self.id = UUID()
        self.lane = lane
        self.controller = controller
    }

    fileprivate func apply(_ next: OverlayLifecyclePhase) {
        switch (phase, next) {
        case (let old, let new) where old == new: break
        case (.awaitingCloseVeto, .presenting), (.awaitingCloseVeto, .presented):
            completed = nil
            publish(next)
        case (_, .dismissing(let reason)), (_, .finished(let reason)):
            let outcome = reason == .dismissed ? completed.map(OverlayOutcome.completed) ?? .ended(reason) : .ended(reason)
            publish(next)
            presentation.resolve(.endedBeforePresentation(outcome))
            switch next {
            case .finished: finish.resolve(outcome)
            default: break
            }
        default: publish(next)
        }
    }

    private func publish(_ next: OverlayLifecyclePhase) {
        phase = next
        withMutation(keyPath: \.state) {}
    }

    fileprivate func markPresented() { presentation.resolve(.presented) }

    public func complete(_ output: Output) {
        switch phase {
        case .queued, .presenting, .presented:
            completed = completed ?? output
            dismiss()
        case .awaitingCloseVeto, .dismissing, .finished: break
        }
    }

    public func dismiss() { controller?.dismiss(id: id, reason: .programmatic) }

    fileprivate func cancelPresentation() {
        completed = nil
        controller?.cancel(id: id)
    }

    public func waitUntilPresented() async throws(CancellationError) -> OverlayPresentation<Output> { try await presentation.wait() }

    public func waitUntilFinished() async throws(CancellationError) -> OverlayOutcome<Output> { try await finish.wait() }
}

public struct SurfaceLease: ~Copyable, Sendable {
    public nonisolated let id: UUID
    public let lane: OverlayLane
    public let priority: Int
    private var releaseAction: (@MainActor @Sendable (UUID) -> Void)?

    fileprivate init(lane: OverlayLane, priority: Int, id: UUID = UUID(), releaseAction: @escaping @MainActor @Sendable (UUID) -> Void) {
        self.id = id
        self.lane = lane
        self.priority = priority
        self.releaseAction = releaseAction
    }

    @MainActor public consuming func release() { releaseAction.take()?(id) }

    deinit {
        switch releaseAction {
        case let action?:
            let leaseID = id
            Task { @MainActor in action(leaseID) }
        case nil: break
        }
    }
}

@MainActor @Observable public final class OverlayController {
    // --- [TYPES]

    private struct Registration {
        let entry: OverlayEntry
        let publishPhase: @MainActor (OverlayLifecyclePhase) -> Void
        let markPresented: @MainActor () -> Void
    }

    private enum PanelSession {
        case headless(present: @MainActor () -> Void, onDismiss: (@MainActor @Sendable (UUID, Bool) -> Void)?)
        case native(SurfacePanel<OverlayEntryHostView>, generation: UUID)
    }

    // --- [STATE]

    public let clock: OverlayClock
    public var windowSpaceBinder: @MainActor @Sendable (NSWindow) -> Void
    public var panelHost: OverlayPanelHost

    @ObservationIgnored private var reducerState: OverlayReducerState
    @ObservationIgnored private var registrations: [UUID: Registration] = [:]
    @ObservationIgnored private var panels: [UUID: PanelSession] = [:]
    @ObservationIgnored weak var windowScope: WindowScope?
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored private var laneRegistrars: [OverlayLane: ObservationRegistrar] = [:]
    @ObservationIgnored private var bandRegistrars: [OverlayBand: ObservationRegistrar] = [:]
    @ObservationIgnored private var bandEntryCache: [OverlayBand: [(slotID: UUID, entry: OverlayEntry, state: OverlaySlotEntry)]] = [:]
    @ObservationIgnored private var canvasVersion: UInt64 = 0
    @ObservationIgnored private var laneVersion: UInt64 = 0
    @ObservationIgnored private var bandVersion: UInt64 = 0
    @ObservationIgnored private var wakeup: (deadline: OverlayInstant, task: Task<Void, Never>)?
    @ObservationIgnored private var sleepGateTask: Task<Void, Never>?
    @ObservationIgnored private var vetoTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingEvents: ArraySlice<OverlayEvent>?
    @ObservationIgnored private let broadcast = Broadcast<OverlayControllerEvent>()

    public init(
        defaultQueue: OverlayQueue? = nil, refillDelay: Duration = .zero, clock: OverlayClock = .continuous, windowSpaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        panelHost: OverlayPanelHost = .live
    ) {
        self.clock = clock
        self.windowSpaceBinder = windowSpaceBinder
        self.panelHost = panelHost
        self.reducerState = OverlayReducerState(defaultQueue: defaultQueue, defaultRefillDelay: refillDelay)
    }

    isolated deinit {
        sleepGateTask?.cancel()
        wakeup?.task.cancel()
        vetoTasks.values.forEach { task in task.cancel() }
        vetoTasks.removeAll()
        dispatch(.ownerReleased(now: clock.now))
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

    var backdropState: (owner: OverlayEntry?, disablesAnimations: Bool) {
        access(keyPath: \.canvasVersion)
        let owner = reducerState.currentBackdropOwner.flatMap { slot in registrations[slot.id]?.entry }
        return (owner, reducerState.backdropDisablesAnimations)
    }

    var modalEntryID: UUID? {
        access(keyPath: \.canvasVersion)
        return reducerState.currentModal?.id
    }

    var consumesEscape: Bool {
        access(keyPath: \.canvasVersion)
        return reducerState.currentModal != nil || reducerState.topInteractiveEntry?.request.allowsInteractiveDismissal == true
    }

    public func slots(in lane: OverlayLane) -> [OverlaySlotEntry] {
        laneRegistrar(for: lane).access(self, keyPath: \.laneVersion)
        return reducerState.orderedEntries.filter { slot in slot.request.lane == lane }
    }

    func entries(in band: OverlayBand) -> [(slotID: UUID, entry: OverlayEntry, state: OverlaySlotEntry)] {
        bandRegistrar(for: band).access(self, keyPath: \.bandVersion)
        return bandEntryCache[band]
            ?? {
                let resolved = reducerState.entriesWithSlots.compactMap { slot, state -> (slotID: UUID, entry: OverlayEntry, state: OverlaySlotEntry)? in
                    state.request.band == band && state.request.backend == .inWindow ? registrations[state.id].map { registration in (slot, registration.entry, state) } : nil
                }.sorted { lhs, rhs in
                    lhs.state.request.position == rhs.state.request.position ? lhs.state.id.uuidString < rhs.state.id.uuidString : lhs.state.request.position < rhs.state.request.position
                }
                bandEntryCache[band] = resolved
                return resolved
            }()
    }

    func entry(for id: UUID) -> OverlayEntry? { registrations[id]?.entry }

    func isBlocked(_ id: UUID, by modalID: UUID?) -> Bool { reducerState.isBlocked(id, by: modalID) }

    var canAttach: Bool { reducerState.mountID == nil && !reducerState.isInvalidated }

    private func laneRegistrar(for lane: OverlayLane) -> ObservationRegistrar {
        switch laneRegistrars[lane] {
        case let registrar?: return registrar
        case nil:
            let registrar = ObservationRegistrar()
            laneRegistrars[lane] = registrar
            return registrar
        }
    }

    private func bandRegistrar(for band: OverlayBand) -> ObservationRegistrar {
        switch bandRegistrars[band] {
        case let registrar?: return registrar
        case nil:
            let registrar = ObservationRegistrar()
            bandRegistrars[band] = registrar
            return registrar
        }
    }

    // --- [LIFECYCLE]

    public static func invalidate(_ controllers: [OverlayController]) { controllers.forEach { controller in controller.invalidate() } }

    public func invalidate() {
        sleepGateTask.take()?.cancel()
        bandEntryCache.removeAll()
        dispatch(.invalidate(now: clock.now))
    }

    public func snapshot() -> OverlaySnapshot {
        access(keyPath: \.canvasVersion)
        OverlayLane.allCases.forEach { lane in laneRegistrar(for: lane).access(self, keyPath: \.laneVersion) }
        return reducerState.snapshot(at: clock.now)
    }

    public func events() -> AsyncStream<OverlayControllerEvent> { reducerState.isInvalidated ? .finished : broadcast.stream() }

    public func setSuspended(_ suspended: Bool) { dispatch(.setSuspended(suspended, now: clock.now)) }

    public func setRenderActivity(_ activity: RenderActivity) { dispatch(.setRenderActivity(activity, now: clock.now)) }

    func observeSleepGate(_ gate: SurfaceSleepGate) {
        sleepGateTask?.cancel()
        setRenderActivity(gate.activity)
        let stream = gate.activities()
        sleepGateTask = Task { @MainActor [weak self] in await stream.prefix(while: { _ in !Task.isCancelled && self != nil }).forEach { activity in self?.setRenderActivity(activity) } }
    }

    // --- [PRESENTATION]

    @discardableResult public func presentResult<Output: Sendable, Content: View>(
        _ descriptor: OverlayDescriptor<Output>, replacing previous: OverlayHandle<Output>? = nil, relativeTo origin: OverlayPresentationContext? = nil,
        @ContentBuilder content: @escaping @MainActor (OverlayHandle<Output>) -> Content
    ) -> OverlayHandle<Output> { submit(descriptor, replacing: previous, parentID: origin?.id, disablesAnimations: false, content: content) }

    @discardableResult public func present<Content: View>(
        _ descriptor: OverlayDescriptor<Void> = OverlayDescriptor(), replacing previous: OverlayHandle<Void>? = nil, relativeTo origin: OverlayPresentationContext? = nil,
        @ContentBuilder content: @escaping @MainActor () -> Content
    ) -> OverlayHandle<Void> { present(descriptor, replacing: previous, parentID: origin?.id, content: content) }

    @discardableResult func present<Content: View>(
        _ descriptor: OverlayDescriptor<Void>, replacing previous: OverlayHandle<Void>?, parentID: UUID?, disablesAnimations: Bool = false, @ContentBuilder content: @escaping @MainActor () -> Content
    ) -> OverlayHandle<Void> { submit(descriptor, replacing: previous, parentID: parentID, disablesAnimations: disablesAnimations) { _ in content() } }

    public func presentValue<Output: Sendable, Content: View>(
        _ descriptor: OverlayDescriptor<Output>, replacing previous: OverlayHandle<Output>? = nil, relativeTo origin: OverlayPresentationContext? = nil,
        @ContentBuilder content: @escaping @MainActor (OverlayHandle<Output>) -> Content
    ) async throws(CancellationError) -> OverlayOutcome<Output> {
        do { try Task.checkCancellation() } catch { throw CancellationError() }
        let handle = presentResult(descriptor, replacing: previous, relativeTo: origin, content: content)
        do throws(CancellationError) { return try await handle.waitUntilFinished() } catch {
            handle.cancelPresentation()
            throw error
        }
    }

    public func confirm(_ configuration: OverlayConfirmConfiguration, relativeTo origin: OverlayPresentationContext? = nil) async throws(CancellationError) -> Bool? {
        let descriptor = OverlayDescriptor<Bool>(lane: configuration.lane, interaction: .modal(), requiresTwoStageEscape: configuration.requiresTwoStageEscape, closeVeto: configuration.closeVeto)
        let outcome = try await presentValue(descriptor, relativeTo: origin) { handle in ConfirmDialogCard(configuration: configuration, handle: handle) }
        return outcome.value
    }

    public func prompt(_ configuration: OverlayPromptConfiguration, relativeTo origin: OverlayPresentationContext? = nil) async throws(CancellationError) -> String? {
        let descriptor = OverlayDescriptor<String>(lane: configuration.lane, interaction: .modal(), requiresTwoStageEscape: configuration.requiresTwoStageEscape, closeVeto: configuration.closeVeto)
        let outcome = try await presentValue(descriptor, relativeTo: origin) { handle in PromptDialogCard(configuration: configuration, handle: handle) }
        return outcome.value
    }

    public func choose<Item: Identifiable & Sendable, Row: View>(
        _ configuration: OverlayChoiceConfiguration<Item>, relativeTo origin: OverlayPresentationContext? = nil, @ContentBuilder row: @escaping @MainActor (Item) -> Row
    ) async throws(CancellationError) -> Item? {
        let descriptor = OverlayDescriptor<Item>(lane: configuration.lane, interaction: .modal())
        let outcome = try await presentValue(descriptor, relativeTo: origin) { handle in ChoiceDialogCard(configuration: configuration, handle: handle, row: row) }
        return outcome.value
    }

    @discardableResult public func presentHUD(_ configuration: OverlayHUDConfiguration, relativeTo origin: OverlayPresentationContext? = nil) -> OverlayHandle<Void> {
        let descriptor = OverlayDescriptor<Void>(lane: configuration.lane, priority: configuration.priority, timeout: configuration.duration, interaction: .passive, allowsInteractiveDismissal: false)
        return present(descriptor, relativeTo: origin) { OverlayHUDCard(configuration: configuration) }
    }

    public func acquireSurfaceLease(lane: OverlayLane, priority: Int = 0) -> SurfaceLease {
        let leaseID = UUID()
        dispatch(.acquireLease(id: leaseID, lane: lane, priority: priority, now: clock.now))
        return SurfaceLease(lane: lane, priority: priority, id: leaseID) { [weak self] id in self?.releaseLease(id: id) }
    }

    public func dismissAll(in lane: OverlayLane? = nil) { dismissAll(in: lane, animated: true) }

    func dismissAll(in lane: OverlayLane?, animated: Bool) { dispatch(.dismissAll(lane: lane, disablesAnimations: !animated, now: clock.now)) }

    private func submit<Output: Sendable, Content: View>(
        _ descriptor: OverlayDescriptor<Output>, replacing previous: OverlayHandle<Output>?, parentID: UUID?, disablesAnimations: Bool,
        @ContentBuilder content: @escaping @MainActor (OverlayHandle<Output>) -> Content
    ) -> OverlayHandle<Output> {
        let handle = OverlayHandle<Output>(lane: descriptor.lane, controller: self)
        let context = OverlayPresentationContext(id: handle.id, descriptor: descriptor, controller: self)
        let entry = OverlayEntry(descriptor, context: context) { content(handle) }
        registrations[handle.id] = Registration(
            entry: entry,
            publishPhase: { [weak handle, weak context] phase in
                context?.phase = phase
                handle?.apply(phase)
            }, markPresented: { [weak handle] in handle?.markPresented() })
        let request = OverlayRequestState(
            id: handle.id, lane: descriptor.lane, band: descriptor.band, backend: descriptor.backend, placement: descriptor.layout.placement, priority: descriptor.priority,
            queue: descriptor.queueOverride ?? reducerState.defaultQueue ?? descriptor.queue, interaction: descriptor.interaction, delay: descriptor.delay, debounceKey: descriptor.debounceKey,
            debounce: descriptor.debounce, refillDelay: descriptor.refillDelay, timeout: descriptor.timeout, allowsInteractiveDismissal: descriptor.allowsInteractiveDismissal,
            requiresTwoStageEscape: descriptor.requiresTwoStageEscape, hasCloseVeto: descriptor.closeVeto != nil, announcement: descriptor.announcement,
            replacement: previous.map { target in .required(target.id) }, parentID: parentID, entranceDisablesAnimations: disablesAnimations)
        dispatch(.submit(request, now: clock.now))
        return handle
    }

    // --- [MOUNT_AND_CANVAS_EVENTS]

    func attach(_ mountID: UUID, active: Bool, clickThrough: Bool = false, activity: RenderActivity? = nil) {
        dispatch(.attach(mountID: mountID, isActive: active, clickThrough: clickThrough, activity: activity, now: clock.now))
    }

    func setActive(_ active: Bool, clickThrough: Bool, mountID: UUID, activity: RenderActivity? = nil) {
        dispatch(.setActive(isActive: active, clickThrough: clickThrough, mountID: mountID, activity: activity, now: clock.now))
    }

    func detach(_ mountID: UUID) { dispatch(.detach(mountID: mountID, now: clock.now)) }

    func canInstall(_ entry: OverlayEntry, mountID: UUID) -> Bool { reducerState.mountID == mountID && reducerState.isPresentationActive && reducerState.entry(id: entry.id)?.phase.isLive == true }

    func install(_ entry: OverlayEntry, mountID: UUID) { dispatch(.install(id: entry.id, mountID: mountID, now: clock.now)) }

    func didPresent(_ entry: OverlayEntry, mountID: UUID) { dispatch(.didPresent(id: entry.id, mountID: mountID, now: clock.now)) }

    func didRemove(_ entry: OverlayEntry, mountID: UUID) { dispatch(.didRemove(id: entry.id, mountID: mountID, now: clock.now)) }

    func dismiss(id: UUID, reason: OverlayCloseReason = .programmatic, disablesAnimations: Bool = false) {
        dispatch(.requestDismiss(id: id, reason: reason, disablesAnimations: disablesAnimations, now: clock.now))
    }

    func cancel(id: UUID, disablesAnimations: Bool = true) { dispatch(.cancel(id: id, disablesAnimations: disablesAnimations, now: clock.now)) }

    func dismissUnlessBeingReplaced(id: UUID) { dispatch(.requestDismissUnlessBeingReplaced(id: id, now: clock.now)) }

    func exit(_ entry: OverlayEntry, mountID: UUID, reason: OverlayCloseReason = .programmatic) { dispatch(.interact(id: entry.id, mountID: mountID, reason: reason, now: clock.now)) }

    func handleEscape(mountID: UUID) { dispatch(.escapePressed(mountID: mountID, now: clock.now)) }

    func handleHostedEscape(in window: NSWindow) -> Bool {
        switch (hostWindow === window, mountID, reducerState.acceptsInput) {
        case (true, let mount?, true) where consumesEscape:
            handleEscape(mountID: mount)
            return true
        case (true, .some, true):
            return reducerState.orderedEntries.reversed().contains { entry in
                switch panels[entry.id] {
                case .native(let panel, _) where entry.phase.isLive && entry.request.interaction.acceptsInput && panel.isPresented:
                    panel.panelWindow?.handleEscape() == true || entry.request.interaction.isModal
                default: false
                }
            }
        default: return false
        }
    }

    func handlePanelEscape(id: UUID) {
        switch panels[id] {
        case .native(let panel, _): _ = panel.panelWindow?.handleEscape()
        case .headless, nil: dispatch(.panelEscapePressed(id: id, now: clock.now))
        }
    }

    func disarmEscape(id: UUID) { dispatch(.disarmEscape(id: id)) }

    func hover(_ isHovered: Bool, over entry: OverlayEntry, mountID: UUID) { dispatch(.hoverChanged(id: entry.id, isHovered: isHovered, mountID: mountID, now: clock.now)) }

    func panelHover(_ isHovered: Bool, over entry: OverlayEntry, generation: UUID) {
        switch (panels[entry.id], mountID) {
        case (.native(_, let current), let mount?) where current == generation: hover(isHovered, over: entry, mountID: mount)
        default: break
        }
    }

    func panelExposure(_ exposure: OverlayPanelExposure, for id: UUID, generation: UUID) {
        switch panels[id] {
        case .native(_, let current) where current == generation: dispatch(.panelExposure(id: id, exposure, now: clock.now))
        default: break
        }
    }

    func setReadingHeld(_ isHeld: Bool, for id: UUID) { dispatch(.readingHeldChanged(id: id, isHeld: isHeld, now: clock.now)) }

    private func releaseLease(id: UUID) { dispatch(.releaseLease(id: id, now: clock.now)) }

    // --- [EFFECT_RUNTIME]

    private func dispatch(_ event: OverlayEvent) {
        switch pendingEvents {
        case .some: pendingEvents?.append(event)
        case nil:
            pendingEvents = [event]
            defer { pendingEvents = nil }
            sequence(state: (), next: { _ in self.pendingEvents?.popFirst() }).forEach { event in OverlayReducer.reduce(&reducerState, event: event).forEach(perform) }
        }
    }

    private func perform(_ effect: OverlayEffect) {
        switch effect {
        case .publishPhase(let id, let phase):
            switch phase {
            case .dismissing: vetoTasks.removeValue(forKey: id)?.cancel()
            default: break
            }
            registrations[id]?.publishPhase(phase)
        case .presented(let id):
            switch registrations[id] {
            case let registration?:
                registration.markPresented()
                broadcast.yield(.presented(id: id, lane: registration.entry.lane))
            case nil: break
            }
        case .resolveHandle(let id, let outcome):
            let registration = registrations.removeValue(forKey: id)
            vetoTasks.removeValue(forKey: id)?.cancel()
            switch registration {
            case let registration?:
                bandEntryCache.removeValue(forKey: registration.entry.band)
                broadcast.yield(.finished(id: id, lane: registration.entry.lane, reason: outcome))
            case nil: break
            }
        case .publishLane(let lane):
            laneVersion &+= 1
            laneRegistrar(for: lane).withMutation(of: self, keyPath: \.laneVersion) {}
        case .publishBand(let band):
            bandEntryCache.removeValue(forKey: band)
            bandVersion &+= 1
            bandRegistrar(for: band).withMutation(of: self, keyPath: \.bandVersion) {}
        case .publishCanvas:
            canvasVersion &+= 1
            withMutation(keyPath: \.canvasVersion) {}
        case .publishEscapeArmed(let id, let isArmed): registrations[id]?.entry.context.isEscapeArmed = isArmed
        case .presentBackend(let id, let backend, let placement): presentPanelBackend(id: id, backend: backend, placement: placement)
        case .dismissBackend(let id, let animated): dismissPanelBackend(id: id, animated: animated)
        case .postAnnouncement(let announcement): AccessibilityNotification.Announcement(announcement).post()
        case .announceEscapeArmed: AccessibilityNotification.Announcement(AttributedString(localized: "Press Escape again to dismiss", bundle: .module)).post()
        case .scheduleWakeup(let deadline): scheduleWakeup(at: deadline)
        case .evaluateCloseVeto(let id, let reason): startCloseVeto(id: id, reason: reason)
        case .publishEvent(let event):
            broadcast.yield(event)
            switch event {
            case .invalidated: broadcast.finish()
            default: break
            }
        }
    }

    private func scheduleWakeup(at deadline: OverlayInstant?) {
        switch (wakeup?.deadline, deadline) {
        case (nil, nil): break
        case (let existing?, let requested?) where existing == requested: break
        default:
            wakeup?.task.cancel()
            wakeup = deadline.map { target in
                (
                    target,
                    Task { @MainActor [weak self, clock] in
                        switch (await Result { () async throws(CancellationError) in try await clock.sleep(until: target) }, self) {
                        case (.success, let owner?) where !Task.isCancelled && owner.wakeup?.deadline == target:
                            owner.wakeup = nil
                            owner.dispatch(.wakeupFired(now: clock.now))
                        default: break
                        }
                    }
                )
            }
        }
    }

    private func startCloseVeto(id: UUID, reason: OverlayCloseReason) {
        switch registrations[id]?.entry.closeVeto {
        case let veto?:
            vetoTasks[id]?.cancel()
            vetoTasks[id] = Task { @MainActor [weak self] in
                let decision = await veto(reason)
                switch self {
                case let owner? where !Task.isCancelled && owner.reducerState.entry(id: id)?.phase == .awaitingCloseVeto(reason):
                    owner.vetoTasks.removeValue(forKey: id)
                    owner.dispatch(.closeVetoResolved(id: id, reason: reason, decision: decision, now: owner.clock.now))
                default: break
                }
            }
        case nil: dispatch(.closeVetoResolved(id: id, reason: reason, decision: .allow, now: clock.now))
        }
    }

    // --- [PANEL_HOSTING]

    private func presentPanelBackend(id: UUID, backend: OverlayBackend, placement: OverlayPlacement) {
        switch (backend, entry(for: id), mountID, panels[id]) {
        case (_, _, _, .headless(let present, _)): present()
        case (.panel(_, let explicit), let entry?, _?, .native(let panel, _)): panel.show(at: explicit ?? placement.defaultPanelPlacement, size: entry.layout.panelSize)
        case (.panel(let profile, let explicit), let entry?, let mount?, nil):
            let panelPlacement = explicit ?? placement.defaultPanelPlacement
            switch panelHost {
            case .headless(let onPresent, let onDismiss):
                let present = { @MainActor () -> Void in onPresent?(id, profile.archetype, panelPlacement) }
                panels[id] = .headless(present: present, onDismiss: onDismiss)
                present()
                install(entry, mountID: mount)
                didPresent(entry, mountID: mount)
            case .live:
                let (panel, generation) = makePanel(for: entry, profile: profile, placement: panelPlacement)
                panels[id] = .native(panel, generation: generation)
                panel.onPresented = { [weak self] in
                    switch (self, self?.panels[id]) {
                    case (let owner?, .native(_, let current)) where current == generation: owner.didPresent(entry, mountID: mount)
                    default: break
                    }
                }
                install(entry, mountID: mount)
                panel.show(at: panelPlacement, size: entry.layout.panelSize)
            }
        default: break
        }
    }

    private func makePanel(for entry: OverlayEntry, profile base: PanelProfile, placement: PanelPlacement) -> (SurfacePanel<OverlayEntryHostView>, UUID) {
        let id = entry.id
        let generation = UUID()
        let descendants = OverlayController(defaultQueue: reducerState.defaultQueue, refillDelay: reducerState.defaultRefillDelay, clock: clock, windowSpaceBinder: windowSpaceBinder)
        var profile = base
        let acceptsInput = entry.interaction.acceptsInput
        profile.ignoresMouseEvents = base.ignoresMouseEvents || !acceptsInput
        profile.allowsKeyWindow = base.allowsKeyWindow && acceptsInput
        profile.allowsMainWindow = base.allowsMainWindow && acceptsInput
        profile.activatesApplication = base.activatesApplication && acceptsInput
        profile.dismissal = entry.allowsInteractiveDismissal ? base.dismissal : .manual
        let standard = SurfaceTransitionConfiguration.standard
        let transition: SurfaceTransitionConfiguration? =
            reducerState.entry(id: id)?.entranceDisablesAnimations == true
            ? SurfaceTransitionConfiguration(openDuration: 0, closeDuration: standard.closeDuration, closedScale: standard.closedScale, curve: standard.curve) : nil
        let notch: NotchBehavior? =
            switch placement {
            case .notch(let geometry, _): NotchBehavior(expandedSize: geometry.expandedSize)
            default: nil
            }
        let panel = SurfacePanel(profile: profile, transitionConfiguration: transition, notchBehavior: notch, overlays: descendants, spaceBinder: windowSpaceBinder) { [weak self] in
            OverlayEntryHostView(entry: entry, controller: self, generation: generation)
        }
        panel.inheritedScope = windowScope
        panel.focusOwner = hostWindow.flatMap { host in NSApp.keyWindow.flatMap { key in key.isKeyWindow && (key === host || containsNativeWindow(key, hostedBy: host)) ? key : nil } }
        panel.onInteractiveDismissRequest = { [weak self, clock] reason in
            switch reason {
            case .escapeKey: self?.dispatch(.panelEscapePressed(id: id, now: clock.now))
            case .resignedKey: self?.dismiss(id: id, reason: .resignedKey)
            case .outsideClick: self?.dismiss(id: id, reason: .outsideClick)
            case .closed, .programmatic: break
            }
        }
        panel.onDismiss = { [weak self] reason in
            switch (self, self?.panels[id]) {
            case (let owner?, .native(let presented, let current)) where current == generation:
                owner.panels[id] = nil
                presented.overlays.invalidate()
                owner.dismiss(id: id, reason: reason == .closed ? .invalidated : .programmatic)
                owner.completePanelRemoval(id: id)
            default: break
            }
        }
        return (panel, generation)
    }

    func containsNativeWindow(_ target: NSWindow, hostedBy host: NSWindow) -> Bool {
        hostWindow === host
            && panels.values.contains { session in
                switch session {
                case .native(let panel, _): panel.panelWindow.map { window in window.owns(target) || panel.overlays.containsNativeWindow(target, hostedBy: window) } == true
                case .headless: false
                }
            }
    }

    private func completePanelRemoval(id: UUID) {
        switch mountID {
        case let mount?: dispatch(.didRemove(id: id, mountID: mount, now: clock.now))
        case nil: break
        }
    }

    private func dismissPanelBackend(id: UUID, animated: Bool) {
        let entry = reducerState.entry(id: id)
        switch (panels[id], entry?.phase) {
        case (.headless(_, let onDismiss), _):
            panels[id] = nil
            onDismiss?(id, animated)
            completePanelRemoval(id: id)
        case (.native(let panel, _), .dismissing):
            panel.overlays.invalidate()
            panel.onPresented = nil
            let reason: PanelDismissReason =
                switch entry?.closeRequest {
                case .escape: .escapeKey
                case .outsideClick: .outsideClick
                case .resignedKey: .resignedKey
                default: .programmatic
                }
            panel.dismiss(reason: reason, animated: animated)
        case (.native(let panel, _), _):
            panels[id] = nil
            panel.overlays.invalidate()
            panel.onPresented = nil
            panel.onDismiss = nil
            panel.dismiss(reason: .programmatic, animated: false)
        case (nil, _): completePanelRemoval(id: id)
        }
    }
}
