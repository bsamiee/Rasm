internal import Accessibility
internal import Algorithms
public import AppKit
internal import Clocks
internal import Concurrency
internal import ConcurrencyExtras
internal import Foundation
internal import IdentifiedCollections
internal import Observation
internal import OrderedCollections
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension Overlay {
    @MainActor public struct Hold: ~Copyable {
        public let reservation: Reservation
        private var release: (@MainActor @Sendable (Reservation.ID) -> Void)?

        fileprivate init(_ reservation: Reservation, release: @escaping @MainActor @Sendable (Reservation.ID) -> Void) { (self.reservation, self.release) = (reservation, release) }

        deinit {
            switch release {
            case let release?: Task { @MainActor [id = reservation.id] in release(id) }
            case nil: break
            }
        }

        public consuming func end() { release.take()?(reservation.id) }
    }
}

@MainActor @Observable public final class OverlayController {
    struct Card: Identifiable, Equatable {
        let id: Overlay.Presentation.ID
        let slot: Tagged<OverlaySchedule.Slot, UUID>
        let lane: Overlay.Lane
        let placement: UnitPoint
        let isBlocked: Bool
        let handoff: Overlay.Handoff?
        let isLeaving: Bool
        let isInPanel: Bool
    }

    struct Backdrop: Equatable {
        let id: Overlay.Presentation.ID
        let style: Overlay.Backdrop
        let takesClicks: Bool
    }

    @Observable fileprivate final class LaneContents { var presentations: [Overlay.Presentation] = [] }

    // --- [SHOWN]

    private(set) var host = OverlaySchedule.Host()
    private(set) var cards: [Card] = []
    private(set) var modal: Overlay.Presentation.ID?
    private(set) var backdrop: Backdrop?
    private(set) var consumesEscape = false
    private(set) var heldBack: [Overlay.Lane.ID: Int] = [:]

    // --- [HELD]

    @ObservationIgnored let scope = WindowScope()
    @ObservationIgnored let canvas = ScreenAnchor()
    @ObservationIgnored private(set) weak var hostWindow: NSWindow?
    private var root: UUID?
    @ObservationIgnored private var schedule = OverlaySchedule()
    @ObservationIgnored private var presentations: [Overlay.Presentation.ID: Overlay.Presentation] = [:]
    @ObservationIgnored private var lanes: [Overlay.Lane.ID: LaneContents] = [:]
    @ObservationIgnored private var panels: [Overlay.Presentation.ID: SurfacePanel<OverlayPanelContent>] = [:]
    @ObservationIgnored private var steps: [Overlay.Presentation.ID: Int] = [:]
    @ObservationIgnored private var sharedPanels: [Overlay.Lane.ID: SurfacePanel<OverlayPanelStack>] = [:]
    @ObservationIgnored private var standing: Set<Overlay.Presentation.ID> = []
    @ObservationIgnored private var departing: Set<Overlay.Presentation.ID> = []
    @ObservationIgnored private(set) var cardFrames: [Overlay.Presentation.ID: CGRect] = [:] { didSet { reportCards() } }
    @ObservationIgnored var onCardsMoved: (@MainActor () -> Void)?
    @ObservationIgnored private let inputsPerTurn: Int
    @ObservationIgnored private var inbox: ArraySlice<OverlaySchedule.Input>?
    @ObservationIgnored private var wake: (deadline: Duration, task: Task<Void, Never>)?
    @ObservationIgnored private let broadcast = Broadcast<Overlay.Event>()
    @ObservationIgnored private let clock: AnyClock<Duration>
    @ObservationIgnored private let epoch: AnyClock<Duration>.Instant
    @ObservationIgnored let panelHost: PanelHost

    public init(clock: any Clock<Duration> = ContinuousClock(), host panelHost: PanelHost = .live, inputsPerTurn: Int = 256) {
        self.inputsPerTurn = max(1, inputsPerTurn)
        self.clock = AnyClock(clock)
        epoch = self.clock.now
        self.panelHost = panelHost
    }

    isolated deinit {
        wake?.task.cancel()
        presentations.values.forEach { $0.confirmation?.cancel() }
        openPanels([])
        openSharedPanels([])
        Task { @MainActor [presentations, broadcast] in
            presentations.values.forEach { presentation in
                let reason = presentation.phase.endReason ?? .ownerReleased
                broadcast.yield(.finished(presentation.id, in: presentation.overlay.lane, reason))
                presentation.enter(.finished(reason))
            }
        }
    }

    // --- [READING]

    public var isAttached: Bool { host.isAttached }

    public var isSuspended: Bool {
        get { host.isSuspended }
        set { enter { $0.isSuspended = newValue } }
    }

    public subscript(lane: Overlay.Lane) -> Overlay.Lane {
        get { schedule.configured(lane) }
        set { send(.configure(newValue)) }
    }

    public func presentations(in lane: Overlay.Lane) -> [Overlay.Presentation] { contents(of: lane.id).presentations }

    public func events(bufferingNewest limit: Int = 256) -> AsyncStream<Overlay.Event> { schedule.isInvalidated ? .finished : broadcast.stream(bufferingPolicy: .bufferingNewest(limit)) }

    var pressOrigin: CGPoint? { canvas.frame.flatMap { frame in NSApp.currentEvent.flatMap { event in event.press }.map { point in CGPoint(x: point.x - frame.minX, y: frame.maxY - point.y) } } }

    func presentation(_ id: Overlay.Presentation.ID) -> Overlay.Presentation? { presentations[id] }

    func isBlocked(_ id: Overlay.Presentation.ID?) -> Bool { modal != nil && id.map { schedule.isBlocked($0, by: modal) } != false }

    func parent(_ origin: Overlay.Presentation?) -> Overlay.Presentation.ID? { origin.flatMap { $0.controller === self ? $0.id : nil } }

    private func contents(of lane: Overlay.Lane.ID) -> LaneContents {
        lanes[lane]
            ?? {
                let contents = LaneContents()
                lanes[lane] = contents
                return contents
            }()
    }

    // --- [PRESENTING]

    @discardableResult public func present<Content: View>(
        _ overlay: Overlay, replacing previous: Overlay.Presentation? = nil, from origin: Overlay.Presentation? = nil, animated: Bool = true, onEnd: (@MainActor (Overlay.EndReason) -> Void)? = nil,
        @ContentBuilder content: @escaping @MainActor () -> Content
    ) -> Overlay.Presentation {
        let presentation = Overlay.Presentation(overlay, controller: self, onEnd: onEnd)
        presentation.update(content)
        submit(presentation, replacing: previous, from: origin, animated: animated)
        return presentation
    }

    public func present<Output: Sendable, Content: View>(
        _ overlay: Overlay, replacing previous: Overlay.Presentation? = nil, from origin: Overlay.Presentation? = nil, @ContentBuilder content: @escaping @MainActor (Overlay.Reply<Output>) -> Content
    ) async -> Output? {
        do { try Task.checkCancellation() } catch { return nil }
        let presentation = Overlay.Presentation(overlay, controller: self)
        presentation.content.update { [weak presentation] in presentation.map { content(Overlay.Reply(presentation: $0)) } }
        submit(presentation, replacing: previous, from: origin, animated: true)
        return await Overlay.Reply<Output>(presentation: presentation).value()
    }

    private func submit(_ presentation: Overlay.Presentation, replacing previous: Overlay.Presentation?, from origin: Overlay.Presentation?, animated: Bool) {
        presentations[presentation.id] = presentation
        send(.submit(.init(id: presentation.id, presentation.overlay, replaces: previous?.id, parent: parent(origin), animated: animated)))
    }

    public func reserve(_ lane: Overlay.Lane, priority: Int = 0) -> Overlay.Hold {
        let reservation = Overlay.Reservation(lane: lane, priority: priority)
        send(.reserve(reservation))
        return Overlay.Hold(reservation) { [weak self] id in self?.send(.release(id)) }
    }

    // --- [DISMISSING]

    public func dismiss(_ reach: Overlay.Reach = .everything, in lane: Overlay.Lane? = nil, animated: Bool = true) { send(.dismissAll(reach, in: lane?.id, animated: animated)) }

    public func invalidate() { send(.invalidate) }

    func dismiss(_ id: Overlay.Presentation.ID, reason: DismissReason, animated: Bool = true) { send(.dismiss(id, reason, animated: animated)) }

    func dismissUnlessReplaced(_ id: Overlay.Presentation.ID) { send(.dismissUnlessReplaced(id)) }

    func withdraw(_ id: Overlay.Presentation.ID, animated: Bool) { send(.withdraw(id, animated: animated)) }

    // --- [INPUT]

    func canMount(from source: UUID) -> Bool { root == nil || root == source }

    func mount(_ window: NSWindow?, exposure: OverlaySchedule.Exposure, from source: UUID) {
        switch canMount(from: source) {
        case true where window != nil || root != nil:
            (root, hostWindow) = (window.map { _ in source }, window)
            enter { ($0.isAttached, $0.exposure) = (window != nil, exposure) }
        default: break
        }
    }

    func enter(_ change: (inout OverlaySchedule.Host) -> Void) {
        var next =
            inbox?.reversed().firstNonNil { input -> OverlaySchedule.Host? in
                switch input {
                case .host(let pending): pending
                default: nil
                }
            } ?? schedule.host
        change(&next)
        send(.host(next))
    }

    func escape(_ id: Overlay.Presentation.ID? = nil) { send(.escape(id)) }

    func disarmEscape(_ id: Overlay.Presentation.ID) { send(.disarm(id)) }

    func hover(_ isHovered: Bool, over id: Overlay.Presentation.ID) { send(.hovered(id, isHovered)) }

    func expose(_ exposure: OverlaySchedule.Exposure, panel id: Overlay.Presentation.ID) { send(.exposed(id, exposure)) }

    func place(_ id: Overlay.Presentation.ID, at frame: CGRect) { cardFrames[id] = standing.contains(id) ? frame : nil }

    func hasCard(at point: CGPoint, inPanelOf lane: Overlay.Lane.ID? = nil) -> Bool {
        cards.contains { card in (card.isInPanel ? card.lane.id : nil) == lane && cardFrames[card.id]?.contains(point) == true }
    }

    private func reportCards() {
        onCardsMoved?()
        sharedPanels.values.forEach { panel in panel.overlays.onCardsMoved?() }
    }

    func renew(_ id: Overlay.Presentation.ID) { send(.renewed(id)) }

    func expand(_ lane: Overlay.Lane.ID) { send(.expand(lane)) }

    func holdReading(_ isHeld: Bool, of id: Overlay.Presentation.ID) { send(.readingHeld(id, isHeld)) }

    func handlesEscape(in window: NSWindow) -> Bool {
        let isReached = hostWindow === window && host.exposure.acceptsInput
        switch (isReached, consumesEscape) {
        case (false, _): return false
        case (true, true):
            escape()
            return true
        case (true, false):
            return schedule.ordered.reversed().contains { entry in
                let panel = panels[entry.id].flatMap { entry.isLive && entry.overlay.interaction.acceptsInput && $0.isPresented ? $0.panelWindow : nil }
                return panel.map { $0.handleEscape() || entry.overlay.interaction.isModal } == true
            }
        }
    }

    func owns(_ target: NSWindow, from host: NSWindow) -> Bool {
        func owns<Content: View>(_ panel: SurfacePanel<Content>) -> Bool { panel.panelWindow.map { $0.owns(target) || panel.overlays.owns(target, from: $0) } == true }
        return hostWindow === host && (panels.values.contains(where: owns) || sharedPanels.values.contains(where: owns))
    }

    // --- [RECEIVING]

    private func send(_ input: OverlaySchedule.Input) {
        switch inbox {
        case .some: inbox?.append(input)
        case nil:
            inbox = [input]
            drain()
        }
    }

    private func drain() {
        sequence(state: self) { $0.inbox?.popFirst() }.prefix(inputsPerTurn).forEach(receive)
        switch inbox?.first {
        case nil: inbox = nil
        case .some: Task { [weak self] in self?.drain() }
        }
    }

    private func receive(_ input: OverlaySchedule.Input) {
        let effects: [OverlaySchedule.Effect]
        switch input {
        case .presented(let id) where !isMounted(id): return
        default: effects = schedule.receive(input, at: epoch.duration(to: clock.now))
        }
        let ordered = schedule.ordered
        ordered.forEach { entry in
            presentations[entry.id]?.enter(entry.phase)
            presentations[entry.id]?.isEscapeArmed = entry.isEscapeArmed
        }
        Dictionary(grouping: ordered.lazy.filter(\.isLive), by: \.overlay.lane.id).values.forEach { peers in
            peers.reversed().enumerated().forEach { depth, entry in presentations[entry.id]?.depth = depth }
        }
        let queued = schedule.waiting.sorted { first, second in first.position < second.position }
        let shown = Dictionary(grouping: chain(ordered.lazy.map(\.request), queued), by: \.overlay.lane.id).mapValues { rows in rows.compactMap { presentations[$0.id] } }
        Set(lanes.keys).union(shown.keys).forEach { contents(of: $0).presentations = shown[$0] ?? [] }
        draw(ordered)
        effects.forEach(perform)
        let attached = schedule.host.isAttached
        let (separate, shared) = schedule.entries.lazy.filter { attached && !$0.request.isInWindow }.partitioned(by: schedule.sharesPanel)
        openPanels(separate)
        openSharedPanels(shared)
        schedule(wakeAt: schedule.deadline)
    }

    private func isMounted(_ id: Overlay.Presentation.ID) -> Bool {
        switch schedule.entries[id: id] {
        case let entry? where schedule.host.isAttached && entry.isLive:
            switch (entry.request.isInWindow, schedule.sharesPanel(entry)) {
            case (true, _): true
            case (false, true): sharedPanels[entry.overlay.lane.id]?.isPresented == true
            case (false, false): panels[id]?.isPresented == true
            }
        default: false
        }
    }

    private func draw(_ ordered: [OverlaySchedule.Entry]) {
        let next = schedule.modal?.id
        let entries = ordered.filter { $0.request.isInWindow || schedule.sharesPanel($0) }
        let (away, present) = entries.partitioned(by: \.isLive)
        let shown = schedule.host.isAttached ? present : []
        let following = entries.compactMap { card(for: $0, beneath: next) }
        let leaving = away.filter { !departing.contains($0.id) }
        let arriving = shown.filter { $0.awaitsPresentation && !standing.contains($0.id) }
        let changed = leaving + arriving
        standing = Set(shown.map(\.id))
        cardFrames = cardFrames.filter { standing.contains($0.key) }
        steps = steps.filter { schedule.entries[id: $0.key] != nil }
        departing = Set(away.map(\.id))
        let animation = changed.contains(where: \.isAnimated) ? scope.animation(changed.lazy.compactMap(\.overlay.animation).first) : nil
        let completions = changed.map { ($0.id, $0.slot, $0.isLive) }
        withAnimation(animation, completionCriteria: .removed) {
            (cards, modal, host, heldBack) = (following, next, schedule.host, schedule.heldBack)
            backdrop = schedule.backdropOwner.flatMap { owner in
                owner.overlay.interaction.backdrop.map { Backdrop(id: owner.id, style: $0, takesClicks: owner.isLive && owner.overlay.interaction.isModal) }
            }
            consumesEscape = next != nil || schedule.topInteractive?.overlay.allowsInteractiveDismissal == true
        } completion: { [weak self] in
            completions.forEach { id, slot, arriving in
                switch self?.schedule.entries[id: id]?.slot {
                case slot?: self?.send(arriving ? .presented(id) : .removed(id))
                default: break
                }
            }
        }
    }

    private func card(for entry: OverlaySchedule.Entry, beneath modal: Overlay.Presentation.ID?) -> Card? {
        let isInPanel = !entry.request.isInWindow
        let placement: UnitPoint? =
            switch (entry.isLive, isInPanel) {
            case (true, _) where !schedule.host.isAttached: nil
            case (false, _) where entry.handoff?.keepsLeavingCard != true: nil
            case (_, true): .center
            case (_, false): entry.overlay.placement.point
            }
        return placement.map { point in
            Card(
                id: entry.id, slot: entry.slot, lane: schedule.lane(entry.overlay.lane), placement: point, isBlocked: !isInPanel && schedule.isBlocked(entry.id, by: modal), handoff: entry.handoff,
                isLeaving: !entry.isLive, isInPanel: isInPanel)
        }
    }

    private func perform(_ effect: OverlaySchedule.Effect) {
        switch effect {
        case .confirmClose(let id, let reason): presentations[id]?.confirmClose(reason) { [weak self] closes in self?.send(.answer(id, reason, closes: closes)) }
        case .announce(let text): AccessibilityNotification.Announcement(text).post()
        case .announceEscape: AccessibilityNotification.Announcement(AttributedString(localized: .pressEscapeAgainToDismiss)).post()
        case .publish(let event):
            broadcast.yield(event)
            switch event {
            case .presented(let id, _): presentations[id]?.shown.resolve(true)
            case .finished(let id, _, let reason): presentations.removeValue(forKey: id)?.enter(.finished(reason))
            case .invalidated: broadcast.finish()
            case .attached, .detached, .answered, .reserved, .released: break
            }
        }
    }

    private func schedule(wakeAt deadline: Duration?) {
        switch deadline {
        case wake?.deadline: break
        case nil: wake.take()?.task.cancel()
        case let deadline?:
            let task = Task { @MainActor [weak self, clock, instant = epoch.advanced(by: deadline)] in
                do {
                    try await clock.sleep(until: instant)
                    try Task.checkCancellation()
                } catch { return }
                self?.wake = nil
                self?.send(.wake)
            }
            exchange(&wake, with: (deadline, task))?.task.cancel()
        }
    }

    // --- [PANELS]

    private func openPanels(_ entries: [OverlaySchedule.Entry]) {
        let shown = Set(entries.lazy.map(\.id))
        panels.filter { !shown.contains($0.key) }.forEach { id, panel in
            panels[id] = nil
            panel.onDismiss = nil
            panel.overlays.invalidate()
            panel.dismiss(animated: false)
        }
        entries.forEach { entry in
            switch (entry.isLive, panels[entry.id]) {
            case (false, let panel?): panel.dismiss(reason: entry.dismissReason, animated: entry.isAnimated)
            case (false, nil): send(.removed(entry.id))
            case (true, nil): openPanel(for: entry)
            case (true, .some): break
            }
        }
    }

    private func openPanel(for entry: OverlaySchedule.Entry) {
        let id = entry.id
        switch (entry.overlay.placement, presentations[id]) {
        case (.panel(let base, let placement, let size), let presentation?):
            let panel = makePanel(base.admitting(entry.overlay), transition: entry.isAnimated ? nil : .instant) { [weak self] in OverlayPanelContent(presentation: presentation, controller: self) }
            panel.onPresented = { [weak self] in self?.send(.presented(id)) }
            panel.onInteractiveDismissRequest = { [weak self] reason in reason == .escape ? self?.escape(id) : self?.dismiss(id, reason: reason) }
            panel.onDismiss = { [weak self] reason in
                let closed = self?.panels.removeValue(forKey: id)
                let completion: OverlaySchedule.Input =
                    switch self?.schedule.entries[id: id] {
                    case let entry? where entry.isLive || reason == .closed: .terminated([id], .dismissed(reason))
                    default: .removed(id)
                    }
                self?.send(completion)
                closed?.overlays.invalidate()
            }
            panels[id] = panel
            switch panel.show(at: placement, size: size, referenceScreen: hostWindow?.screen, cascade: step(of: entry)) {
            case true: return
            case false:
                panels[id] = nil
                send(.terminated([id], .placementUnavailable))
            }
        case (.panel, nil), (.window, _), (.inline, _): return
        }
    }

    private func step(of entry: OverlaySchedule.Entry) -> CGFloat {
        let lane = schedule.configured(entry.overlay.lane)
        switch lane.panels {
        case .shared, .separate(cascade: 0): return 0
        case .separate(let cascade):
            let peers = schedule.entries.lazy.filter { $0.id != entry.id && $0.overlay.lane.id == lane.id && $0.overlay.placement == entry.overlay.placement }
            let taken = Set(peers.compactMap { self.steps[$0.id] })
            let step = (0...taken.count).first { !taken.contains($0) } ?? 0
            steps[entry.id] = step
            return CGFloat(step) * cascade
        }
    }

    private func openSharedPanels(_ entries: [OverlaySchedule.Entry]) {
        let lanes = OrderedDictionary(grouping: entries, by: \.overlay.lane.id)
        sharedPanels.filter { lanes[$0.key] == nil }.forEach { lane, panel in
            sharedPanels[lane] = nil
            panel.onDismiss = nil
            panel.overlays.invalidate()
            panel.dismiss(animated: false)
        }
        lanes.elements.compactMap { lane, entries in sharedPanels[lane] == nil ? entries.first(where: \.isLive) : nil }.forEach(openSharedPanel)
    }

    private func openSharedPanel(for entry: OverlaySchedule.Entry) {
        switch entry.overlay.placement {
        case .panel(let base, let placement, let size):
            let lane = entry.overlay.lane.id
            var profile = base.admitting(entry.overlay)
            (profile.dismissal, profile.takesClicksOnCardsAlone) = (.manual, false)
            let panel = makePanel(profile, transition: .instant) { [weak self] in OverlayPanelStack(controller: self, lane: lane, placement: placement.edge) }
            panel.onDismiss = { [weak self] reason in
                let closed = self?.sharedPanels.removeValue(forKey: lane)
                let members = self?.cards.filter { $0.isInPanel && $0.lane.id == lane }.map(\.id) ?? []
                self?.send(.terminated(members, .dismissed(reason)))
                closed?.overlays.invalidate()
            }
            (base.takesClicksOnCardsAlone ? panel : nil)?.setHitRegion { [weak self] point, _ in self?.hasCard(at: point, inPanelOf: lane) == true }
            sharedPanels[lane] = panel
            switch panel.show(at: placement, size: size, referenceScreen: hostWindow?.screen) {
            case true: return
            case false:
                sharedPanels[lane] = nil
                standing.subtract(schedule.entries.lazy.filter { $0.overlay.lane.id == lane && !$0.request.isInWindow }.map(\.id))
                send(.terminated([entry.id], .placementUnavailable))
            }
        case .window, .inline: return
        }
    }

    private func makePanel<Content: View>(_ profile: PanelProfile, transition: SurfaceTransitionConfiguration?, content: @escaping () -> Content) -> SurfacePanel<Content> {
        let nested = OverlayController(clock: clock, host: panelHost)
        let panel = SurfacePanel(profile: profile, transitionConfiguration: transition, overlays: nested, host: panelHost) { content() }
        panel.inheritedScope = scope
        panel.focusOwner = hostWindow.flatMap { host in NSApp.keyWindow.flatMap { $0 === host || owns($0, from: host) ? $0 : nil } }
        return panel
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
    @MainActor fileprivate var press: CGPoint? {
        switch type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            ProcessInfo.processInfo.systemUptime - timestamp < 1 ? window?.convertPoint(toScreen: locationInWindow) : nil
        default: nil
        }
    }
}

extension OverlaySchedule.Entry {
    fileprivate var dismissReason: DismissReason {
        switch phase {
        case .dismissing(.dismissed(let reason)): reason
        case .queued, .presenting, .presented, .confirmingClose, .dismissing, .finished: .programmatic
        }
    }
}

extension PanelPlacement {
    fileprivate var edge: UnitPoint {
        switch self {
        case .screen(let point, _, _): point
        case .anchored(_, .top, _, _, _), .beside(_, .top, _, _, _): .bottom
        case .anchored, .beside, .cursor, .notch, .frame: .top
        }
    }
}

extension PanelProfile {
    fileprivate func admitting(_ overlay: Overlay) -> Self {
        var profile = self
        let acceptsInput = overlay.interaction.acceptsInput
        profile.ignoresMouseEvents = ignoresMouseEvents || !acceptsInput
        (profile.keyFocus, profile.allowsMainWindow, profile.activatesApplication) = (acceptsInput ? keyFocus : .never, allowsMainWindow && acceptsInput, activatesApplication && acceptsInput)
        profile.dismissal = overlay.allowsInteractiveDismissal ? dismissal : .manual
        return profile
    }
}
