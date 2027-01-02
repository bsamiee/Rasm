internal import Accessibility
internal import Algorithms
public import AppKit
internal import CasePathsCore
internal import Clocks
internal import Concurrency
internal import ConcurrencyExtras
internal import DequeModule
public import Foundation
internal import IdentifiedCollections
internal import Observation
internal import Pointer
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable public final class OverlayController {
    struct Card: Identifiable, Equatable {
        let id: Overlay.Presentation.ID
        let slot: Tagged<OverlaySchedule.Slot, UUID>
        let queue: Overlay.Queue
        let placement: UnitPoint
        let isBlocked: Bool
        let replacementTransition: Overlay.ReplacementTransition?
        let isLeaving: Bool
        let panel: Overlay.Presentation.ID?
    }

    struct Backdrop: Equatable {
        let id: Overlay.Presentation.ID
        let style: Overlay.Backdrop
        let takesClicks: Bool
    }

    @Observable fileprivate final class QueueContents { var presentations: [Overlay.Presentation] = [] }

    private(set) var host = OverlaySchedule.Host()
    private(set) var cards: [Card] = []
    private(set) var modal: Overlay.Presentation.ID?
    private(set) var backdrop: Backdrop?
    private(set) var consumesEscape = false
    private(set) var heldBack: [Overlay.Queue.ID: Int] = [:]

    @ObservationIgnored let scope = WindowScope()
    @ObservationIgnored let canvas = ScreenAnchor()
    @ObservationIgnored private(set) weak var hostWindow: NSWindow?

    private var root: UUID?

    @ObservationIgnored private var nextRoot: Deferred<UUID?, Never>?
    @ObservationIgnored private var questions: [UUID: (root: UUID?, cancel: @MainActor () -> Void)] = [:]
    @ObservationIgnored private var schedule = OverlaySchedule()
    @ObservationIgnored private var presentations: [Overlay.Presentation.ID: Overlay.Presentation] = [:]
    @ObservationIgnored private var queues: [Overlay.Queue.ID: QueueContents] = [:]
    @ObservationIgnored private let panels: OverlayPanels
    @ObservationIgnored private var mounted: [Overlay.Presentation.ID: Bool] = [:]
    @ObservationIgnored private(set) var cardFrames: [Overlay.Presentation.ID: CGRect] = [:]
    @ObservationIgnored var onCardsMoved: (@MainActor () -> Void)?
    @ObservationIgnored var onUnhandledEscape: (@MainActor () -> Bool)?
    @ObservationIgnored weak var presentingController: OverlayController?
    @ObservationIgnored private let currentEvent: @MainActor () -> NSEvent?
    @ObservationIgnored private let inputsPerTurn: Int
    @ObservationIgnored private var inbox: Deque<OverlaySchedule.Input>?
    @ObservationIgnored private var wake: (deadline: Duration, task: Task<Void, any Error>)?
    @ObservationIgnored private let broadcast = Broadcast<Overlay.Event>()
    @ObservationIgnored private let clock: AnyClock<Duration>
    @ObservationIgnored private let epoch: AnyClock<Duration>.Instant
    @ObservationIgnored let panelHost: PanelHost

    public init(
        clock: any Clock<Duration> = ContinuousClock(), host panelHost: PanelHost = .live, inputsPerTurn: Int = 256, panelTheme: Theme? = nil,
        currentEvent: @escaping @MainActor () -> NSEvent? = { NSApp.currentEvent }
    ) {
        self.currentEvent = currentEvent
        self.inputsPerTurn = max(1, inputsPerTurn)
        self.clock = clock.timeline
        epoch = self.clock.now
        self.panelHost = panelHost
        panels = OverlayPanels { [clock = self.clock] in OverlayController(clock: clock, host: panelHost, inputsPerTurn: inputsPerTurn, currentEvent: currentEvent) }
        root = panelTheme.map { theme in
            let source = UUID()
            scope.capture(theme, at: \.theme, by: source)
            enter { ($0.isAttached, $0.exposure) = (true, .visible(acceptsInput: true, activity: .active)) }
            return source
        }
    }

    isolated deinit {
        wake?.task.cancel()
        nextRoot?.resolve(nil)
        questions.values.forEach { $0.cancel() }
        presentations.values.forEach { $0.confirmation?.cancel() }
        panels.closeAll()
        Task { @MainActor [presentations, broadcast] in
            presentations.values.forEach { presentation in
                let reason = presentation.phase.endReason ?? .ownerReleased
                broadcast.yield(.finished(presentation.id, in: presentation.overlay.queue, reason))
                presentation.enter(.finished(reason))
            }
            broadcast.finish()
        }
    }

    // --- [READING]

    public var isAttached: Bool { host.isAttached }

    public var isSuspended: Bool {
        get { host.isSuspended }
        set { enter { $0.isSuspended = newValue } }
    }

    var pressOrigin: CGPoint? {
        let press = currentEvent().flatMap { event in event.window === canvas.window ? event.press(at: panelHost.uptime()) : nil }
        return canvas.frame.flatMap { frame in press.map { point in CGPoint(x: point.x - frame.minX, y: frame.maxY - point.y) } }
    }

    public subscript(queue: Overlay.Queue) -> Overlay.Queue {
        get { schedule.configured(queue) }
        set { send(.configure(newValue)) }
    }

    public func presentations(in queue: Overlay.Queue) -> [Overlay.Presentation] {
        switch queues[queue.id] {
        case let contents?: return contents.presentations
        case nil:
            let contents = QueueContents()
            contents.presentations = requests.compactMap { $0.overlay.queue.id == queue.id ? presentations[$0.id] : nil }
            queues[queue.id] = contents
            return contents.presentations
        }
    }

    private var requests: some Sequence<OverlaySchedule.Request> { chain(schedule.entries.lazy.map(\.request), schedule.waiting) }
    public func events(bufferingNewest limit: Int = 256) -> AsyncStream<Overlay.Event> { schedule.isInvalidated ? .finished : broadcast.stream(bufferingPolicy: .bufferingNewest(max(0, limit))) }

    func presentation(_ id: Overlay.Presentation.ID) -> Overlay.Presentation? { presentations[id] }

    func isBlocked(_ id: Overlay.Presentation.ID?, uncovering covered: Overlay.Presentation.ID? = nil) -> Bool {
        let modal = covered == nil ? modal : schedule.modal(uncovering: covered)?.id
        return modal != nil && id.map { schedule.isBlocked($0, by: modal) } != false
    }

    func parent(_ origin: Overlay.Presentation?) -> Overlay.Presentation.ID? { origin.flatMap { $0.controller === self ? $0.id : nil } }
    func members(of panel: Overlay.Presentation.ID) -> [OverlaySchedule.Entry] { schedule.entries.filter { $0.panel == panel && !$0.request.isInWindow } }

    // --- [PRESENTING]

    @discardableResult public func present<Content: View>(
        _ overlay: Overlay, replacing previous: Overlay.Presentation? = nil, from origin: Overlay.Presentation? = nil, animated: Bool = true,
        announcing wording: (@Sendable (Locale) -> AttributedString)? = nil, onEnd: (@MainActor (Overlay.EndReason) -> Void)? = nil, @ContentBuilder content: @escaping @MainActor () -> Content
    ) -> Overlay.Presentation {
        let presentation = Overlay.Presentation(overlay, controller: self, announcing: wording, onEnd: onEnd)
        presentation.content.update(content)
        submit(presentation, replacing: previous, from: origin, animated: animated)
        return presentation
    }

    public func present<Output: Sendable, Content: View>(
        _ overlay: Overlay, replacing previous: Overlay.Presentation? = nil, from origin: Overlay.Presentation? = nil, @ContentBuilder content: @escaping @MainActor (Overlay.Reply<Output>) -> Content
    ) async -> Output? {
        let presentation = Overlay.Presentation(overlay, controller: self)
        presentation.content.update { [weak presentation] in presentation.map { content(Overlay.Reply(presentation: $0)) } }
        submit(presentation, replacing: previous, from: origin)
        return await Overlay.Reply<Output>(presentation: presentation).value()
    }

    public func reserve(_ queue: Overlay.Queue, priority: Int = 0) -> Overlay.Hold {
        let reservation = Overlay.Reservation(queue: queue, priority: priority)
        send(.reserve(reservation))
        return Overlay.Hold(reservation) { [weak self] id in self?.send(.release(id)) }
    }

    private func submit(_ presentation: Overlay.Presentation, replacing previous: Overlay.Presentation?, from origin: Overlay.Presentation?, animated: Bool = true) {
        switch presentation.overlay.placement {
        case .window where root != nil && hostWindow == nil && !schedule.isInvalidated: presentation.enter(.finished(.placementUnavailable))
        case .window, .panel, .inline:
            presentations[presentation.id] = presentation
            send(.submit(.init(id: presentation.id, presentation.overlay, replaces: previous?.id, parent: parent(origin), animated: animated, announces: presentation.announces)))
        }
    }

    // --- [DISMISSING]

    public func dismiss(_ reach: Overlay.Reach = .everything, in queue: Overlay.Queue? = nil, animated: Bool = true) { send(.dismissAll(reach, in: queue?.id, animated: animated)) }
    public func invalidate() { send(.invalidate) }

    // --- [ROOT]

    func canMount(from source: UUID) -> Bool { !schedule.isInvalidated && (root == nil || root == source) }

    func mount(_ window: NSWindow?, exposure: OverlaySchedule.Exposure, from source: UUID) {
        switch window {
        case let window? where canMount(from: source):
            (root, hostWindow) = (source, window)
            enter { ($0.isAttached, $0.exposure) = (true, exposure) }
            nextRoot.take()?.resolve(root)
        case nil where root == source:
            (root, hostWindow) = (nil, nil)
            enter { ($0.isAttached, $0.exposure) = (false, exposure) }
            questions.keys.filter { questions[$0]?.root == source }.forEach { questions.removeValue(forKey: $0)?.cancel() }
        case nil, .some: return
        }
    }

    func enter(_ change: (inout OverlaySchedule.Host) -> Void) {
        var next = inbox?.reversed().firstNonNil { $0.host } ?? schedule.host
        change(&next)
        send(.host(next))
    }

    func answer(on window: NSWindow?, makeAlert: () -> NSAlert) async -> NSApplication.ModalResponse? {
        let supplied = panelHost.answer
        let token = window == nil && supplied == nil ? await attachedRoot() : root
        let owner = window == nil || window === hostWindow ? token : nil
        var accepts: Bool { !Task.isCancelled && !schedule.isInvalidated && (owner == nil || root == owner) }
        let target = window ?? hostWindow
        let ask = supplied ?? target.map { window in { @MainActor (alert: NSAlert) in await alert.beginSheetModal(for: window) } }
        switch ask {
        case let ask? where accepts:
            let (id, alert, answered) = (UUID(), makeAlert(), Deferred<NSApplication.ModalResponse?, Never>())
            questions[id] = (
                owner,
                {
                    answered.resolve(nil)
                    target?.sheets.filter { $0 === alert.window }.forEach { target?.endSheet($0, returnCode: .cancel) }
                }
            )
            let task = Task.immediate { @MainActor in answered.resolve(await ask(alert)) }
            defer {
                questions[id] = nil
                task.cancel()
            }
            switch await answered.outcome() {
            case .success(let response): return accepts ? response : nil
            case nil:
                questions[id]?.cancel()
                return nil
            }
        default: return nil
        }
    }

    private func attachedRoot() async -> UUID? {
        switch root {
        case let root?: return root
        case nil where schedule.isInvalidated: return nil
        case nil:
            let next = nextRoot ?? Deferred()
            nextRoot = next
            return await next.outcome()?.get() ?? nil
        }
    }

    // --- [INPUT]

    func escape(_ id: Overlay.Presentation.ID) {
        switch currentEvent() {
        case let event? where event.type == .keyDown && event.isARepeat: return
        case nil, .some: send(.escape(id))
        }
    }
    func disarmEscape() {
        send(schedule.entries.compactMap { $0.isEscapeArmed ? .disarm($0.id) : nil })
        presentingController?.disarmEscape()
    }

    func place(_ id: Overlay.Presentation.ID, at frame: CGRect) {
        switch schedule.entries[id: id] {
        case let entry? where mounted[id] == true && cardFrames[id] != frame:
            cardFrames[id] = frame
            reportCards(in: entry.sharedPanel)
        case .some, nil: return
        }
    }

    func hasCard(at point: CGPoint, inPanel panel: Overlay.Presentation.ID? = nil) -> Bool {
        schedule.entries.contains { $0.sharedPanel == panel && $0.isReachable && cardFrames[$0.id]?.contains(point) == true }
    }

    func handlesEscape(in window: NSWindow) -> Bool { hostWindow === window && host.exposure.acceptsInput && (routeEscape() || onUnhandledEscape?() == true) }

    func routeEscape(in panel: Overlay.Presentation.ID? = nil) -> Bool {
        let target = schedule.entries.last { entry in (panel == nil || !entry.request.isInWindow && entry.panel == panel) && entry.takesEscape && isMounted(entry) }
        switch target {
        case let entry? where panel == nil && !entry.request.isInWindow && panels.panel(entry.panel)?.overlays.routeEscape() == true: return true
        case let entry?:
            escape(entry.id)
            return true
        case nil: return false
        }
    }

    func owns(_ target: NSWindow, from host: NSWindow) -> Bool { hostWindow === host && panels.owns(target) }

    private func reportCards(in panel: Overlay.Presentation.ID?) { (panel.flatMap { panels.panel($0)?.overlays } ?? self).onCardsMoved?() }

    // --- [RECEIVING]

    func send(_ inputs: some Collection<OverlaySchedule.Input>) {
        switch inbox {
        case nil where inputs.isEmpty: return
        case .some: inbox?.append(contentsOf: inputs)
        case nil:
            inbox = Deque(inputs)
            drain()
        }
    }

    func send(_ input: OverlaySchedule.Input) { send(CollectionOfOne(input)) }

    private func drain() {
        sequence(state: self) { $0.inbox?.popFirst() }.prefix(inputsPerTurn).forEach(receive)
        switch inbox {
        case let rest? where rest.isEmpty: inbox = nil
        case .some: Task { [weak self] in self?.drain() }
        case nil: return
        }
    }

    private func receive(_ input: OverlaySchedule.Input) {
        let now = epoch.duration(to: clock.now)
        let prior = schedule.entries.ids
        let reply = input.replyID
        let mounted = input.presented.map { schedule.entries[id: $0].map(isMounted) == true } ?? true
        let answered = input.reply.map { presentations[$0]?.answer != nil } ?? true
        let effects = mounted && answered ? schedule.receive(input, at: now) : []
        let entries = schedule.entries
        let moved = entries.filter { entry in cardFrames[entry.id] != nil && presentations[entry.id]?.exposure != entry.exposure }
        entries.forEach { entry in
            let presentation = presentations[entry.id]
            presentation?.enter(entry.phase, replying: entry.id == reply)
            presentation?.isEscapeArmed = entry.isEscapeArmed
            presentation?.exposure = entry.exposure
        }
        moved.map(\.sharedPanel).forEach(reportCards(in:))
        consumesEscape = schedule.topInteractive != nil
        input.refresh(entriesChanged: entries.ids != prior, wakeDue: wake.map { $0.deadline <= now } ?? false)?.perform(on: self, entries: entries.elements)
        effects.forEach { perform($0, reply: reply) }
        schedule(wakeAt: schedule.deadline)
    }

    private func isMounted(_ entry: OverlaySchedule.Entry) -> Bool { schedule.host.isAttached && entry.isLive && (entry.request.isInWindow || panels.panel(entry.panel) != nil) }

    fileprivate func updateQueue() {
        heldBack = schedule.heldBack
        let observed = queues.isEmpty ? [:] : Dictionary(grouping: requests.lazy.compactMap { self.presentations[$0.id] }, by: \.overlay.queue.id)
        queues.forEach { id, queue in queue.presentations = observed[id] ?? [] }
    }

    fileprivate func draw(_ ordered: [OverlaySchedule.Entry]) {
        Dictionary(grouping: ordered.lazy.filter(\.isLive), by: \.overlay.queue.id).values.forEach { peers in
            peers.reversed().enumerated().forEach { depth, entry in presentations[entry.id]?.depth = depth }
        }
        let next = schedule.modal?.id
        let attached = schedule.host.isAttached
        let entries = ordered.filter { attached && ($0.request.isInWindow || $0.sharedPanel != nil) }
        let following = Dictionary(grouping: entries.compactMap { card(for: $0, beneath: next) }, by: \.panel)
        let changed = entries.filter { mounted[$0.id] != $0.isLive && (!$0.isLive || $0.awaitsPresentation) }
        mounted = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.isLive) })
        cardFrames = cardFrames.filter { mounted[$0.key] == true }
        let transitions = Dictionary(uniqueKeysWithValues: changed.map { entry in (entry.id, entry.isAnimated ? scope.animation(entry.overlay.animation) : nil) })
        let animation = changed.firstNonNil { transitions[$0.id] ?? nil }
        let owner = schedule.backdropOwner
        let incoming = owner.flatMap { entry in entry.overlay.interaction.backdrop.map { Backdrop(id: entry.id, style: $0, takesClicks: entry.isLive && entry.overlay.interaction.is(\.modal)) } }
        let timing = incoming?.style.animation ?? backdrop?.style.animation
        let backdropMotion = owner?.isAnimated ?? backdrop.flatMap { transitions[$0.id].map { $0 != nil } } ?? true
        var transaction = Transaction()
        scope.theme.motion.apply(.custom(backdropMotion ? timing ?? animation : nil), to: &transaction, policy: scope.motionPolicy)
        withTransaction(transaction) { backdrop = incoming }
        scope.theme.motion.apply(.custom(animation), to: &transaction, policy: scope.motionPolicy)
        transaction.overlayAnimations = transitions
        let (instant, animated) = changed.partitioned { (transitions[$0.id] ?? nil) != nil }
        transaction.addAnimationCompletion(criteria: .removed) { [weak self, root, completions = animated.map({ ($0.id, $0.slot, $0.isLive) })] in
            let finished = completions.filter { id, slot, arriving in self?.root == root && self?.schedule.entries[id: id].map { $0.slot == slot && $0.isLive == arriving } == true }
            self?.send(finished.map { id, _, arriving in arriving ? .presented(id) : .removed(id) })
        }
        withTransaction(transaction) {
            (cards, modal, host) = (following[nil] ?? [], next, schedule.host)
            updateQueue()
            panels.draw(following)
        }
        panels.update(ordered.lazy.filter { attached && !$0.request.isInWindow }, cards: following, in: self)
        send(instant.map { $0.isLive ? .presented($0.id) : .removed($0.id) })
    }

    private func card(for entry: OverlaySchedule.Entry, beneath modal: Overlay.Presentation.ID?) -> Card? {
        let isInPanel = !entry.request.isInWindow
        let placement: UnitPoint? =
            switch (entry.isLive, isInPanel) {
            case (false, _) where entry.replacementTransition?.descriptor.keepsLeavingCard != true: nil
            case (_, true): .center
            case (_, false): entry.overlay.placement.window
            }
        return placement.map { point in
            Card(
                id: entry.id, slot: entry.slot, queue: schedule.queue(entry.overlay.queue), placement: point, isBlocked: schedule.isBlocked(entry.id, by: modal),
                replacementTransition: entry.replacementTransition, isLeaving: !entry.isLive, panel: isInPanel ? entry.panel : nil)
        }
    }

    private func perform(_ effect: OverlaySchedule.Effect, reply: Overlay.Presentation.ID?) {
        switch effect {
        case .confirmClose(let id, let reason): presentations[id]?.confirmClose(reason) { [weak self] closes in self?.send(.answer(id, reason, closes: closes)) }
        case .announce(let id): (presentations[id]?.takeAnnouncement(in: scope.locale)).map { AccessibilityNotification.Announcement($0) }?.post()
        case .announceEscape: schedule.entries.last(where: \.isEscapeArmed)?.overlay.escapeHint.map { AccessibilityNotification.Announcement($0.message.resolved(in: scope.locale)) }?.post()
        case .publish(let event):
            broadcast.yield(event)
            switch event {
            case .presented(let id, _): presentations[id]?.shown.resolve(true)
            case .finished(let id, _, let reason): presentations.removeValue(forKey: id)?.enter(.finished(reason), replying: id == reply)
            case .invalidated:
                (root, hostWindow) = (nil, nil)
                exchange(&questions, with: [:]).values.forEach { $0.cancel() }
                broadcast.finish()
                nextRoot.take()?.resolve(nil)
            case .attached, .detached, .answered, .reserved, .released: return
            }
        }
    }

    private func schedule(wakeAt deadline: Duration?) {
        switch deadline {
        case wake?.deadline: return
        case let next:
            let following = next.map { next in
                (
                    deadline: next,
                    task: Task { @MainActor [weak self, clock, instant = epoch.advanced(by: next)] in
                        try await clock.sleep(until: instant)
                        try Task.checkCancellation()
                        self?.wake = nil
                        self?.send(.wake)
                    }
                )
            }
            exchange(&wake, with: following)?.task.cancel()
        }
    }
}

extension Overlay {
    @MainActor public struct Hold: ~Copyable {
        public let reservation: Reservation
        private struct Release: Sendable {
            let perform: @MainActor @Sendable (Reservation.ID) -> Void

            func enqueue(_ id: Reservation.ID) { Task { @MainActor in perform(id) } }
        }

        private var release: Release?

        fileprivate init(_ reservation: Reservation, release: @escaping @MainActor @Sendable (Reservation.ID) -> Void) { (self.reservation, self.release) = (reservation, Release(perform: release)) }

        deinit { release?.enqueue(reservation.id) }

        public consuming func end() { release.take()?.perform(reservation.id) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Overlay.Presentation: Equatable { public nonisolated static func == (lhs: Overlay.Presentation, rhs: Overlay.Presentation) -> Bool { lhs === rhs } }

extension Sequence where Element == OverlayController {
    @MainActor public var front: OverlayController? {
        let focused = [NSApp.keyWindow, NSApp.mainWindow].compactMap(\.self).flatMap(\.owners)
        let mounted = compactMap { controller in controller.hostWindow.map { (ObjectIdentifier($0), controller) } }
        let controllers = Dictionary(mounted, uniquingKeysWith: { first, _ in first })
        return chain(focused, NSApp.orderedWindows).firstNonNil { controllers[ObjectIdentifier($0)] }
    }
}

extension NSWindow { fileprivate var owners: [NSWindow] { Array(sequence(first: self) { (window: NSWindow) -> NSWindow? in window.parent ?? window.sheetParent }) } }

extension NSEvent {
    @MainActor fileprivate func press(at now: TimeInterval) -> CGPoint? {
        MouseButton.Change(self)?.button.flatMap { _, phase in phase != .dragged && (0...NSEvent.doubleClickInterval).contains(now - timestamp) ? window?.convertPoint(toScreen: locationInWindow) : nil
        }
    }
}

extension OverlaySchedule.Input.Refresh {
    @MainActor fileprivate func perform(on controller: OverlayController, entries: [OverlaySchedule.Entry]) {
        switch self {
        case .queue: controller.updateQueue()
        case .cards: controller.draw(entries)
        }
    }
}
