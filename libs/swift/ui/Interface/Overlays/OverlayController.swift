import Accessibility
public import Foundation
import HeapModule
import Observation
import OrderedCollections
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

@MainActor public struct OverlayConfiguration {
    // --- [PLACEMENT]

    public enum Placement: Hashable, CaseIterable, Sendable {
        case topLeading, top, topTrailing, leading, center, trailing, bottomLeading, bottom, bottomTrailing

        var alignment: Alignment {
            switch self {
                case .topLeading: .topLeading
                case .top: .top
                case .topTrailing: .topTrailing
                case .leading: .leading
                case .center: .center
                case .trailing: .trailing
                case .bottomLeading: .bottomLeading
                case .bottom: .bottom
                case .bottomTrailing: .bottomTrailing
            }
        }
    }

    // --- [INTERACTION]

    public enum Interaction: Sendable {
        case nonmodal, passive
        case modal(backdrop: Color = .black.opacity(0.24), dismissOnBackdrop: Bool = true)

        var isModal: Bool {
            if case .modal = self { true } else { false }
        }

        var acceptsInput: Bool {
            if case .passive = self { false } else { true }
        }
    }

    // --- [CONFIGURATION]

    let alignment: Placement
    let priority: Int
    let delay: Duration
    let timeout: Duration?
    let announcement: AttributedString?
    let interaction: Interaction
    let allowsInteractiveDismissal: Bool
    let transition: AnyTransition

    public init(
        alignment: Placement = .topTrailing,
        priority: Int = 0,
        delay: Duration = .zero,
        timeout: Duration? = nil,
        announcement: String? = nil,
        interaction: Interaction = .nonmodal,
        allowsInteractiveDismissal: Bool = true,
        transition: AnyTransition = AnyTransition(OpacityTransition()),
    ) {
        self.init(
            spokenAnnouncement: announcement.map { AttributedString($0) },
            alignment: alignment,
            priority: priority,
            delay: delay,
            timeout: timeout,
            interaction: interaction,
            allowsInteractiveDismissal: allowsInteractiveDismissal,
            transition: transition,
        )
    }

    init(
        spokenAnnouncement: AttributedString?,
        alignment: Placement = .topTrailing,
        priority: Int = 0,
        delay: Duration = .zero,
        timeout: Duration? = nil,
        interaction: Interaction = .nonmodal,
        allowsInteractiveDismissal: Bool = true,
        transition: AnyTransition = AnyTransition(OpacityTransition()),
    ) {
        self.alignment = alignment
        self.priority = priority
        self.delay = max(.zero, delay)
        self.timeout = timeout.map { max(.zero, $0) }
        announcement = spokenAnnouncement
        self.interaction = interaction
        self.allowsInteractiveDismissal = allowsInteractiveDismissal
        self.transition = transition
    }
}

@MainActor @Observable public final class OverlayHandle: Identifiable {
    // --- [LIFECYCLE]

    public enum End: Equatable, Sendable {
        case dismissed, replaced, replacementUnavailable, timedOut, invalidated, ownerReleased
    }

    public enum Presentation: Equatable, Sendable {
        case presented
        case endedBeforePresentation(End)
    }

    public enum State: Equatable, Sendable {
        case queued, presenting, presented
        case dismissing(End)
        case finished(End)

        var isLive: Bool {
            switch self {
                case .presenting, .presented: true
                case .queued, .dismissing, .finished: false
            }
        }
    }

    public nonisolated let id = UUID()
    public var state: State {
        access(keyPath: \.state)
        return committedState
    }

    @ObservationIgnored fileprivate var committedState: State = .queued {
        didSet {
            switch committedState {
                case .presented: presentation.resolve(.presented)
                case .dismissing(let reason): presentation.resolve(.endedBeforePresentation(reason))
                case .finished(let reason):
                    presentation.resolve(.endedBeforePresentation(reason))
                    finish.resolve(reason)
                case .queued, .presenting: break
            }
        }
    }
    @ObservationIgnored fileprivate weak var controller: OverlayController?
    @ObservationIgnored private let presentation = OverlayReceipt<Presentation>()
    @ObservationIgnored private let finish = OverlayReceipt<End>()

    fileprivate init(controller: OverlayController) {
        self.controller = controller
    }

    fileprivate func publishState() {
        withMutation(keyPath: \.state) {}
    }

    public func dismiss() {
        controller?.dismiss(self)
    }

    func dismissUnlessBeingReplaced() {
        controller?.dismissUnlessBeingReplaced(self)
    }

    func setReadingHeld(_ held: Bool) {
        controller?.setReadingHeld(held, for: self)
    }

    public func waitUntilPresented() async throws(CancellationError) -> Presentation {
        try await presentation.wait()
    }

    public func waitUntilFinished() async throws(CancellationError) -> End {
        try await finish.wait()
    }
}

@MainActor final class OverlayEntry: Identifiable {
    enum Installation {
        case pending, installed, detached
    }

    enum Refresh {
        case current(disablesAnimations: Bool)
        case deferred
        case withdrawn
    }

    nonisolated var id: UUID { handle.id }
    let handle: OverlayHandle
    let content: @MainActor () -> AnyView
    let configuration: OverlayConfiguration
    let timeout: OverlayCountdown?
    private(set) var entranceDisablesAnimations = false
    var exitDisablesAnimations = false
    fileprivate var installation = Installation.pending
    var isInstalled: Bool { installation == .installed }
    fileprivate var refreshSource: (@MainActor (Installation) -> Refresh)?
    fileprivate var isRefreshDeferred = false
    fileprivate(set) var refreshRevision: UUID?
    fileprivate var isCheckingInstallation = false
    var isHovered = false
    fileprivate var readingHeld = false
    var announcement: AttributedString?

    init(
        handle: OverlayHandle,
        content: @escaping @MainActor () -> AnyView,
        configuration: OverlayConfiguration,
        refreshSource: (@MainActor (Installation) -> Refresh)?,
    ) {
        self.handle = handle
        self.content = content
        self.configuration = configuration
        self.refreshSource = refreshSource
        timeout = configuration.timeout.map(OverlayCountdown.init)
        announcement = configuration.announcement
    }

    fileprivate func refresh() -> Refresh {
        guard !isRefreshDeferred else { return .deferred }
        let result = refreshSource?(installation) ?? .current(disablesAnimations: false)
        switch result {
            case .current(let disablesAnimations):
                if handle.committedState == .queued { entranceDisablesAnimations = disablesAnimations }
            case .deferred:
                isRefreshDeferred = true
            case .withdrawn: break
        }
        return result
    }
}

// --- [SERVICES] --------------------------------------------------------------------------

@MainActor @Observable public final class OverlayController {
    // --- [STORAGE]

    enum Replacement {
        case required(OverlayHandle)
        case preferred(OverlayHandle)

        var handle: OverlayHandle {
            switch self {
                case .required(let handle), .preferred(let handle): handle
            }
        }

        func retargeted(to handle: OverlayHandle) -> Self {
            switch self {
                case .required: .required(handle)
                case .preferred: .preferred(handle)
            }
        }
    }

    private struct Request: Comparable {
        let entry: OverlayEntry
        let eligibleAt: ContinuousClock.Instant
        let priority: Int
        let position: UInt64
        var replacement: Replacement?

        static func == (left: Self, right: Self) -> Bool {
            left.priority == right.priority && left.position == right.position
        }

        static func < (left: Self, right: Self) -> Bool {
            left.priority == right.priority ? left.position < right.position : left.priority > right.priority
        }
    }

    private struct CanvasState {
        var mount: UUID?
        var activation: UUID?
        var clickThrough = false
        var slots: OrderedDictionary<UUID, [OverlayEntry]> = [:]
        var backdropDisablesAnimations = false

        var isPresentationActive: Bool { activation != nil }
        var acceptsInput: Bool { isPresentationActive && !clickThrough }
    }

    private let capacity: UInt
    private let refillDelay: Duration
    @ObservationIgnored private var canvas = CanvasState() {
        didSet { canvasChanged = true }
    }
    @ObservationIgnored private var canvasChanged = false
    @ObservationIgnored private var changedHandles: OrderedDictionary<UUID, OverlayHandle> = [:]
    @ObservationIgnored private var isPublishing = false
    @ObservationIgnored private var isAdvancing = false
    @ObservationIgnored private var needsAdvance = false
    @ObservationIgnored private var isSuspended = false
    @ObservationIgnored private var isInvalidated = false
    @ObservationIgnored private var waiting: [UUID: Request] = [:]
    @ObservationIgnored private var nextPosition: UInt64 = 0
    @ObservationIgnored private var replacements: [UUID: UUID] = [:]
    @ObservationIgnored private var wakeup: (deadline: ContinuousClock.Instant, task: Task<Void, Never>)?
    @ObservationIgnored private var refill: OverlayCountdown?

    public init(capacity: UInt = 1, refillDelay: Duration = .zero) {
        self.capacity = max(1, capacity)
        self.refillDelay = max(.zero, refillDelay)
    }

    // --- [LIFETIME]

    isolated deinit {
        let retired = retireAll(because: .ownerReleased)
        publish()
        withExtendedLifetime(retired) {}
    }

    public static func invalidate(_ controllers: [OverlayController]) {
        let retired = controllers.flatMap { controller -> [OverlayEntry] in
            guard !controller.isInvalidated else { return [] }
            controller.isInvalidated = true
            return controller.retireAll(because: .invalidated)
        }
        for controller in controllers { controller.publish() }
        withExtendedLifetime(retired) {}
    }

    private func retireAll(because end: OverlayHandle.End) -> [OverlayEntry] {
        let queued = waiting.values.sorted(using: KeyPathComparator(\.position)).map(\.entry)
        let retired = queued + canvas.slots.values.joined()
        scheduleWakeup(nil)
        refill?.cancel()
        refill = nil
        waiting.removeAll()
        replacements.removeAll()
        if canvas.isPresentationActive { canvas.activation = nil }
        if !canvas.slots.isEmpty {
            canvas.backdropDisablesAnimations = true
            canvas.slots.removeAll()
        }
        for entry in retired {
            entry.timeout?.cancel()
            let reason = if case .dismissing(let reason) = entry.handle.committedState { reason } else { end }
            commit(entry.handle, state: .finished(reason))
        }
        return retired
    }

    // --- [OBSERVATION]

    private var renderedCanvas: CanvasState {
        access(keyPath: \.renderedCanvas)
        return canvas
    }

    var mount: UUID? { renderedCanvas.mount }
    var windowActivation: UUID? { renderedCanvas.activation }
    var isWindowActive: Bool { renderedCanvas.acceptsInput }
    var slots: OrderedDictionary<UUID, [OverlayEntry]> { renderedCanvas.slots }

    private func commit(_ handle: OverlayHandle, state: OverlayHandle.State) {
        guard handle.committedState != state else { return }
        handle.committedState = state
        changedHandles[handle.id] = handle
    }

    private func publish() {
        guard !isPublishing else { return }
        isPublishing = true
        while canvasChanged || !changedHandles.isEmpty {
            let publishCanvas = canvasChanged
            let handles = changedHandles.values
            canvasChanged = false
            changedHandles.removeAll(keepingCapacity: true)
            if publishCanvas { withMutation(keyPath: \.renderedCanvas) {} }
            for handle in handles { handle.publishState() }
        }
        isPublishing = false
    }

    // --- [REQUESTS]

    @discardableResult
    public func present<Content: View>(
        _ configuration: OverlayConfiguration = .init(),
        replacing previous: OverlayHandle? = nil,
        @ContentBuilder content: @escaping @MainActor () -> Content,
    ) -> OverlayHandle {
        present(configuration, replacement: previous.map(Replacement.required), refreshSource: nil, content: content)
    }

    @discardableResult
    func present<Content: View>(
        _ configuration: OverlayConfiguration,
        replacement: Replacement?,
        refreshSource: (@MainActor (OverlayEntry.Installation) -> OverlayEntry.Refresh)?,
        @ContentBuilder content: @escaping @MainActor () -> Content,
    ) -> OverlayHandle {
        let handle = OverlayHandle(controller: self)
        if let end = submissionEnd(for: replacement) {
            handle.committedState = .finished(end)
            return handle
        }
        let entry = OverlayEntry(handle: handle, content: { AnyView(content()) }, configuration: configuration, refreshSource: refreshSource)
        if case .withdrawn = entry.refresh() {
            handle.committedState = .finished(.dismissed)
            return handle
        }
        if let end = submissionEnd(for: replacement) {
            handle.committedState = .finished(end)
            return handle
        }
        let applicable = replacement.flatMap { candidate in canReplace(candidate.handle) ? candidate : nil }
        let target = applicable?.handle.id
        let superseded = target.flatMap { waiting[replacements[$0] ?? $0] }
        let pendingReplacement: Replacement? = applicable.flatMap { candidate in
            guard let superseded else { return candidate }
            return superseded.replacement.map { previous in candidate.retargeted(to: previous.handle) }
        }
        let request = Request(
            entry: entry,
            eligibleAt: superseded?.eligibleAt ?? .now.advanced(by: configuration.delay),
            priority: configuration.priority,
            position: superseded?.position ?? nextPosition,
            replacement: pendingReplacement,
        )
        if let superseded {
            dequeue(superseded.entry.id)
        } else {
            nextPosition += 1
        }
        waiting[handle.id] = request
        if let target = pendingReplacement?.handle.id { replacements[target] = handle.id }
        if let superseded { commit(superseded.entry.handle, state: .finished(.replaced)) }
        if superseded == nil, isActive, !isAdvancing, canAdmit, let wakeup,
            case let deadline = min(wakeup.deadline, request.eligibleAt), deadline > .now
        {
            scheduleWakeup(deadline)
        } else {
            advance()
        }
        return handle
    }

    private func submissionEnd(for replacement: Replacement?) -> OverlayHandle.End? {
        if isInvalidated { return .invalidated }
        if case .required(let handle)? = replacement, !canReplace(handle) { return .replacementUnavailable }
        return nil
    }

    private func canReplace(_ handle: OverlayHandle) -> Bool {
        handle.controller === self && (handle.committedState == .queued || reservedSlot(for: handle) != nil)
    }

    public func dismissAll() {
        let pending = waiting.values.sorted(using: KeyPathComparator(\.position))
        let live = canvas.slots.values.joined().filter(\.handle.committedState.isLive)
        guard !pending.isEmpty || !live.isEmpty else { return }
        waiting.removeAll()
        replacements.removeAll()
        for request in pending { commit(request.entry.handle, state: .finished(.dismissed)) }
        for entry in live { beginDeparture(entry, reason: .dismissed) }
        advance()
    }

    public func setSuspended(_ suspended: Bool) {
        guard isSuspended != suspended else { return }
        isSuspended = suspended
        advance()
    }

    func dismiss(_ handle: OverlayHandle, reason: OverlayHandle.End = .dismissed, disablesAnimations: Bool = false) {
        if let request = dequeue(handle.id, finishing: reason) {
            let deadlineIsDue = wakeup.map { wakeup in wakeup.deadline <= .now } ?? false
            if isAdvancing || request.entry.isRefreshDeferred || (refill != nil && !waitsForVacancy) || deadlineIsDue {
                advance()
            } else {
                if waiting.isEmpty { scheduleWakeup(nil) }
                publish()
            }
            return
        }
        guard let entry = canvas.slots.values.joined().first(where: { entry in entry.handle === handle }),
            entry.handle.committedState.isLive
        else { return }
        beginDeparture(entry, reason: reason, disablesAnimations: disablesAnimations)
        advance()
    }

    fileprivate func dismissUnlessBeingReplaced(_ handle: OverlayHandle) {
        guard replacements[handle.id] == nil, let entry = reservedSlot(for: handle)?.value.last else { return }
        beginDeparture(entry, reason: .dismissed)
        advance()
    }

    @discardableResult
    private func dequeue(_ id: UUID, finishing reason: OverlayHandle.End? = nil) -> Request? {
        guard let request = waiting.removeValue(forKey: id) else { return nil }
        if let target = request.replacement?.handle.id { replacements[target] = nil }
        if let reason { commit(request.entry.handle, state: .finished(reason)) }
        return request
    }

    // --- [MOUNT]

    private var isActive: Bool { canvas.isPresentationActive && !isSuspended }
    var canAttach: Bool { mount == nil && !isInvalidated }

    func attach(_ id: UUID, active: Bool, clickThrough: Bool = false) {
        guard canAttach else { return }
        canvas.mount = id
        canvas.activation = active ? UUID() : nil
        canvas.clickThrough = clickThrough
        advance()
    }

    func setActive(_ active: Bool, clickThrough: Bool, mount id: UUID) {
        guard !isInvalidated, canvas.mount == id, canvas.isPresentationActive != active || canvas.clickThrough != clickThrough else { return }
        canvas.clickThrough = clickThrough
        if canvas.isPresentationActive != active {
            canvas.activation = active ? UUID() : nil
            if !active { settleDepartures() }
        }
        advance()
    }

    func detach(_ id: UUID) {
        guard canvas.mount == id else { return }
        canvas.mount = nil
        canvas.activation = nil
        for entry in canvas.slots.values.joined() {
            if entry.isInstalled { entry.installation = .detached }
            entry.isHovered = false
        }
        settleDepartures()
        advance()
    }

    // --- [CANVAS]

    var modal: OverlayEntry? {
        access(keyPath: \.renderedCanvas)
        return currentModal
    }

    private var currentModal: OverlayEntry? {
        canvas.slots.values.reversed().lazy.compactMap { entries in
            entries.last(where: \.isInstalled)
        }.first(where: \.configuration.interaction.isModal)
    }

    var backdrop: (owner: OverlayEntry?, disablesAnimations: Bool) {
        access(keyPath: \.renderedCanvas)
        return (currentBackdrop, canvas.backdropDisablesAnimations)
    }

    private var currentBackdrop: OverlayEntry? {
        if let currentModal { return currentModal }
        for entries in canvas.slots.values.reversed() {
            if let outgoing = entries.last(where: { entry in entry.isInstalled && entry.configuration.interaction.isModal }) { return outgoing }
        }
        return nil
    }

    var top: OverlayEntry? {
        if let modal { return modal }
        let current = slots.values.reversed().lazy.compactMap { entries in entries.last(where: \.isInstalled) }
        return current.first { entry in
            entry.handle.state.isLive && entry.configuration.interaction.acceptsInput
        }
    }

    func exit(_ entry: OverlayEntry, mount id: UUID) {
        guard canvas.mount == id, canvas.acceptsInput, entry.isInstalled, entry.handle.committedState.isLive,
            entry.configuration.interaction.acceptsInput, entry.configuration.allowsInteractiveDismissal,
            currentModal.map({ $0 === entry }) ?? true
        else { return }
        dismiss(entry.handle)
    }

    func hover(_ hovered: Bool, over entry: OverlayEntry, mount id: UUID) {
        let modal = currentModal
        guard canvas.mount == id, entry.isInstalled, entry.handle.committedState.isLive,
            entry.isHovered != hovered, !hovered || (canvas.acceptsInput && (modal == nil || modal === entry))
        else { return }
        entry.isHovered = hovered
        updateReading(entry, modal: modal)
    }

    fileprivate func setReadingHeld(_ held: Bool, for handle: OverlayHandle) {
        guard handle.committedState.isLive, let entry = canvas.slots.values.joined().first(where: { entry in entry.handle === handle }),
            entry.timeout != nil, entry.readingHeld != held
        else { return }
        entry.readingHeld = held
        updateReading(entry, modal: currentModal)
    }

    func prepare(_ entry: OverlayEntry, mount id: UUID) -> Bool {
        guard canvas.mount == id, let activation = canvas.activation, entry.handle.committedState.isLive else { return false }
        if entry.isInstalled { return true }
        guard !entry.isCheckingInstallation else { return false }
        entry.isCheckingInstallation = true
        defer { entry.isCheckingInstallation = false }
        let refresh = entry.refresh()
        guard canvas.mount == id, canvas.activation == activation, entry.handle.committedState.isLive else { return false }
        switch refresh {
            case .current: return true
            case .deferred: return false
            case .withdrawn:
                dismiss(entry.handle, disablesAnimations: entry.entranceDisablesAnimations)
                return false
        }
    }

    func sourceDidChange(for handle: OverlayHandle) {
        if let entry = waiting[handle.id]?.entry, entry.isRefreshDeferred {
            entry.isRefreshDeferred = false
            advance()
        } else if let entry = canvas.slots.values.joined().first(where: { entry in entry.handle === handle }), entry.isRefreshDeferred {
            entry.isRefreshDeferred = false
            entry.refreshRevision = UUID()
            canvasChanged = true
            publish()
        }
    }

    func install(_ entry: OverlayEntry, mount id: UUID) {
        guard !entry.isInstalled, prepare(entry, mount: id) else { return }
        let previous = currentBackdrop
        entry.installation = .installed
        if currentBackdrop !== previous { canvas.backdropDisablesAnimations = entry.entranceDisablesAnimations }
        if let predecessor = retainedPredecessor(of: entry) {
            beginDeparture(predecessor, reason: .replaced, disablesAnimations: entry.entranceDisablesAnimations)
        }
        updateReading()
        canvasChanged = true
        publish()
    }

    func didPresent(_ entry: OverlayEntry, mount id: UUID) {
        guard canvas.mount == id, entry.isInstalled, entry.handle.committedState == .presenting else { return }
        commit(entry.handle, state: .presented)
        updateReading(entry, modal: currentModal)
        publish()
    }

    func didRemove(_ entry: OverlayEntry, mount id: UUID) {
        guard canvas.mount == id, entry.isInstalled, case .dismissing(let reason) = entry.handle.committedState else { return }
        remove(entry, reason: reason)
        advance()
    }

    // --- [ADMISSION]

    private func advance() {
        guard !isAdvancing else {
            needsAdvance = true
            return
        }
        isAdvancing = true
        var deadline: ContinuousClock.Instant?
        repeat {
            needsAdvance = false
            if !waitsForVacancy {
                refill?.cancel()
                refill = nil
            }
            deadline = isActive ? admitRequests() : nil
        } while needsAdvance
        isAdvancing = false
        if waitsForVacancy, isActive {
            refill?.resume { [weak self] in
                guard let self else { return }
                refill = nil
                advance()
            }
        } else {
            refill?.pause()
        }
        scheduleWakeup(deadline)
        updateReading()
        publish()
    }

    private var hasRoom: Bool { UInt(canvas.slots.count) < capacity }
    private var waitsForVacancy: Bool { waiting.count > replacements.count }
    private var canAdmit: Bool { hasRoom && refill == nil }

    private func reservedSlot(for handle: OverlayHandle) -> (key: UUID, value: [OverlayEntry])? {
        guard handle.committedState.isLive else { return nil }
        return canvas.slots.first { slot in slot.value.last?.handle === handle }
    }

    private func retainedPredecessor(of entry: OverlayEntry) -> OverlayEntry? {
        reservedSlot(for: entry.handle)?.value.dropLast().last(where: \.handle.committedState.isLive)
    }

    private func paceVacancy() {
        guard canAdmit, waitsForVacancy, refillDelay > .zero else { return }
        refill = OverlayCountdown(refillDelay)
    }

    private func admitRequests() -> ContinuousClock.Instant? {
        let now = ContinuousClock.now
        let candidates: [Request] =
            if canAdmit {
                Array(waiting.values)
            } else {
                replacements.values.compactMap { waiting[$0] }
            }
        var ready = Heap(candidates.lazy.filter { request in request.eligibleAt <= now })
        while !needsAdvance, canAdmit || !replacements.isEmpty, let request = ready.popMin() {
            let entry = request.entry
            let target = request.replacement?.handle.id
            guard waiting[entry.id] != nil, target != nil || canAdmit else { continue }
            let refresh = entry.refresh()
            guard let current = waiting[entry.id], current.entry === entry else { continue }
            if case .deferred = refresh { break }
            if case .withdrawn = refresh {
                dequeue(entry.id, finishing: .dismissed)
                continue
            }
            guard isActive, current.replacement?.handle.id == target else { break }
            let destination: (UUID, [OverlayEntry])? =
                if let replacement = current.replacement {
                    reservedSlot(for: replacement.handle)
                } else {
                    canAdmit ? (entry.id, []) : nil
                }
            guard let (slot, entries) = destination else { continue }
            let disablesAnimations = entry.entranceDisablesAnimations
            dequeue(entry.id)
            canvas.slots[slot] = entries + [entry]
            if let predecessor = entries.last, predecessor.installation == .pending {
                beginDeparture(predecessor, reason: .replaced, disablesAnimations: disablesAnimations)
            } else if entries.isEmpty {
                paceVacancy()
            }
            commit(entry.handle, state: .presenting)
        }
        let upcoming = candidates.lazy.filter { [self] request in
            request.eligibleAt > now && (canAdmit || request.replacement != nil)
        }
        return upcoming.map(\.eligibleAt).min()
    }

    private func scheduleWakeup(_ deadline: ContinuousClock.Instant?) {
        guard wakeup?.deadline != deadline else { return }
        wakeup?.task.cancel()
        wakeup = deadline.map { deadline in
            (
                deadline,
                Task { @MainActor [weak self] in
                    do {
                        try await ContinuousClock().sleep(until: deadline)
                        try Task.checkCancellation()
                        self?.wakeup = nil
                        self?.advance()
                    } catch {}
                },
            )
        }
    }

    // --- [DEPARTURE]

    private func beginDeparture(_ entry: OverlayEntry, reason: OverlayHandle.End, disablesAnimations: Bool = false) {
        guard entry.handle.committedState.isLive else { return }
        if let successorID = replacements[entry.id], let replacement = waiting[successorID]?.replacement {
            switch replacement {
                case .preferred:
                    let predecessor = retainedPredecessor(of: entry)?.handle
                    waiting[successorID]?.replacement = predecessor.map { replacement.retargeted(to: $0) }
                    replacements[entry.id] = nil
                    if let predecessor { replacements[predecessor.id] = successorID }
                case .required:
                    dequeue(successorID, finishing: .replacementUnavailable)
            }
        }
        entry.timeout?.cancel()
        entry.readingHeld = false
        entry.exitDisablesAnimations = disablesAnimations
        if canvas.isPresentationActive, entry.isInstalled {
            commit(entry.handle, state: .dismissing(reason))
        } else {
            remove(entry, reason: reason)
        }
    }

    private func settleDepartures() {
        for entry in canvas.slots.values.joined() {
            if case .dismissing(let reason) = entry.handle.committedState { remove(entry, reason: reason) }
        }
    }

    private func remove(_ entry: OverlayEntry, reason: OverlayHandle.End) {
        guard let (slot, entries) = canvas.slots.first(where: { slot in slot.value.contains { $0 === entry } }) else { return }
        let wasFull = !hasRoom
        let affectsBackdrop = entries.contains { entry in entry.isInstalled && entry.configuration.interaction.isModal }
        let previous = affectsBackdrop ? currentBackdrop : nil
        let remaining = entries.filter { $0 !== entry }
        canvas.slots[slot] = remaining.isEmpty ? nil : remaining
        if affectsBackdrop, currentBackdrop !== previous { canvas.backdropDisablesAnimations = entry.exitDisablesAnimations }
        if remaining.isEmpty, wasFull { paceVacancy() }
        commit(entry.handle, state: .finished(reason))
        entry.refreshSource = nil
    }

    // --- [READING]

    private func updateReading() {
        let modal = currentModal
        for entry in canvas.slots.values.joined() where entry.handle.committedState.isLive {
            updateReading(entry, modal: modal)
        }
    }

    private func updateReading(_ entry: OverlayEntry, modal: OverlayEntry?) {
        let visible = canvas.isPresentationActive && entry.isInstalled && (modal == nil || modal === entry)
        let accessible = visible && canvas.acceptsInput
        if !accessible {
            entry.isHovered = false
            entry.readingHeld = false
        }
        guard visible, accessible || !entry.configuration.interaction.acceptsInput,
            !isSuspended, entry.handle.committedState == .presented
        else {
            entry.timeout?.pause()
            return
        }
        if accessible, let announcement = entry.announcement {
            entry.announcement = nil
            AccessibilityNotification.Announcement(announcement).post()
        }
        if entry.isHovered || entry.readingHeld {
            entry.timeout?.pause()
        } else {
            entry.timeout?.resume { [weak self, weak handle = entry.handle] in
                guard let self, let handle else { return }
                dismiss(handle, reason: .timedOut)
            }
        }
    }
}
