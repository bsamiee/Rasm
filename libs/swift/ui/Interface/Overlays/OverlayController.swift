internal import Accessibility
internal import Algorithms
public import AppKit
internal import Clocks
internal import Concurrency
internal import ConcurrencyExtras
internal import Foundation
internal import IdentifiedCollections
internal import Observation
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
            case nil: ()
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
        let panel: Overlay.Presentation.ID?
    }

    struct Backdrop: Equatable {
        let id: Overlay.Presentation.ID
        let style: Overlay.Backdrop
        let takesClicks: Bool
    }

    @Observable fileprivate final class LaneContents {
        private(set) var presentations: [Overlay.Presentation] = []

        func show(_ next: [Overlay.Presentation]) { presentations = next }
    }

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
    @ObservationIgnored private var nextRoot: Deferred<UUID?, Never>?
    @ObservationIgnored private var questions: [UUID: (root: UUID, cancel: @MainActor () -> Void)] = [:]
    @ObservationIgnored private var schedule = OverlaySchedule()
    @ObservationIgnored private var presentations: [Overlay.Presentation.ID: Overlay.Presentation] = [:]
    @ObservationIgnored private var lanes: [Overlay.Lane.ID: LaneContents] = [:]
    @ObservationIgnored private lazy var panels = OverlayPanels(of: self, on: clock, host: panelHost)
    @ObservationIgnored private var standing: Set<Overlay.Presentation.ID> = []
    @ObservationIgnored private var departing: Set<Overlay.Presentation.ID> = []
    @ObservationIgnored private(set) var cardFrames: [Overlay.Presentation.ID: CGRect] = [:] { didSet { reportCards() } }
    @ObservationIgnored var onCardsMoved: (@MainActor () -> Void)?
    @ObservationIgnored private let inputsPerTurn: Int
    @ObservationIgnored private var inbox: ArraySlice<OverlaySchedule.Input>?
    @ObservationIgnored private var wake: (deadline: Duration, task: Task<Void, any Error>)?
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
        panels.update([], sharing: { _ in false })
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

    var pressOrigin: CGPoint? {
        let press = NSApp.currentEvent.flatMap { event in event.window === canvas.window ? event.press : nil }
        return canvas.frame.flatMap { frame in press.map { point in CGPoint(x: point.x - frame.minX, y: frame.maxY - point.y) } }
    }

    func presentation(_ id: Overlay.Presentation.ID) -> Overlay.Presentation? { presentations[id] }

    func isBlocked(_ id: Overlay.Presentation.ID?, uncovering covered: Overlay.Presentation.ID? = nil) -> Bool {
        let modal = covered == nil ? modal : schedule.modal(uncovering: covered)?.id
        return modal != nil && id.map { schedule.isBlocked($0, by: modal) } != false
    }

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
        presentation.content.update(content)
        submit(presentation, replacing: previous, from: origin, animated: animated)
        return presentation
    }

    @discardableResult func present<Content: View>(
        _ overlay: Overlay, replacing previous: Overlay.Presentation? = nil, holdsAutomaticTimeout: Bool? = nil, announcing wording: (@Sendable (Locale) -> AttributedString)?,
        @ContentBuilder content: @escaping @MainActor () -> Content
    ) -> Overlay.Presentation {
        let presentation = Overlay.Presentation(overlay, controller: self, announcing: wording)
        presentation.content.update(content)
        submit(presentation, replacing: previous, holdsAutomaticTimeout: holdsAutomaticTimeout)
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

    private func submit(
        _ presentation: Overlay.Presentation, replacing previous: Overlay.Presentation?, from origin: Overlay.Presentation? = nil, animated: Bool = true, holdsAutomaticTimeout: Bool? = nil
    ) {
        presentations[presentation.id] = presentation
        send(
            .submit(
                .init(
                    id: presentation.id, presentation.overlay, replaces: previous?.id, parent: parent(origin), animated: animated, announces: presentation.announces,
                    holdsAutomaticTimeout: holdsAutomaticTimeout)))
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

    // --- [ROOT]

    func canMount(from source: UUID) -> Bool { root == nil || root == source }

    func mount(_ window: NSWindow?, exposure: OverlaySchedule.Exposure, from source: UUID) {
        switch (root, window) {
        case (nil, let window?), (source, let window?):
            (root, hostWindow) = (source, window)
            enter { ($0.isAttached, $0.exposure) = (true, exposure) }
            nextRoot.take()?.resolve(source)
        case (source, nil):
            let abandoned = questions.filter { $0.value.root == source }
            (root, hostWindow) = (nil, nil)
            enter { ($0.isAttached, $0.exposure) = (false, exposure) }
            questions = questions.filter { abandoned[$0.key] == nil }
            abandoned.values.forEach { $0.cancel() }
        case (nil, nil), (.some, _): ()
        }
    }

    func enter(_ change: (inout OverlaySchedule.Host) -> Void) {
        var next = inbox?.reversed().firstNonNil(\.host) ?? schedule.host
        change(&next)
        send(.host(next))
    }

    func answer(_ alert: NSAlert, on window: NSWindow?) async -> NSApplication.ModalResponse? {
        let attached = window == nil ? await attachedRoot() : nil
        switch window ?? (attached == root ? hostWindow : nil) {
        case let window? where !Task.isCancelled:
            let (id, answered) = (UUID(), present(alert, on: window))
            questions[id] = attached.map { root in (root, { answered.resolve(nil) }) }
            let response = await answered.outcome()?.get() ?? nil
            questions[id] = nil
            window.sheets.filter { $0 === alert.window }.forEach { window.endSheet($0, returnCode: .cancel) }
            return response
        case .some, nil: return nil
        }
    }

    private func present(_ alert: NSAlert, on window: NSWindow) -> Deferred<NSApplication.ModalResponse?, Never> {
        let answered = Deferred<NSApplication.ModalResponse?, Never>()
        alert.beginSheetModal(for: window) { response in answered.resolve(response) }
        return answered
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

    func escape(_ id: Overlay.Presentation.ID? = nil) { send(.escape(id)) }

    func disarmEscape(_ id: Overlay.Presentation.ID) { send(.disarm(id)) }

    func hover(_ isHovered: Bool, over id: Overlay.Presentation.ID) { send(.hovered(id, isHovered)) }

    func expose(_ exposure: OverlaySchedule.Exposure, panel id: Overlay.Presentation.ID) { send(.exposed(id, exposure)) }

    func place(_ id: Overlay.Presentation.ID, at frame: CGRect) { cardFrames[id] = standing.contains(id) ? frame : nil }

    func hasCard(at point: CGPoint, inPanel panel: Overlay.Presentation.ID? = nil) -> Bool { cards.contains { card in card.panel == panel && cardFrames[card.id]?.contains(point) == true } }

    private func reportCards() {
        onCardsMoved?()
        panels.reportCards()
    }

    func renew(_ id: Overlay.Presentation.ID) { send(.renewed(id)) }

    func expand(_ lane: Overlay.Lane.ID) { send(.expand(lane)) }

    func holdReading(_ isHeld: Bool, of id: Overlay.Presentation.ID) { send(.readingHeld(id, isHeld)) }

    func holdAutomaticTimeout(_ isHeld: Bool?, of id: Overlay.Presentation.ID) { send(.automaticTimeoutHeld(id, isHeld)) }

    func handlesEscape(in window: NSWindow) -> Bool {
        let modal = schedule.modal?.id
        let reached = schedule.entries.last { entry in
            entry.isLive && entry.overlay.interaction.acceptsInput && (entry.overlay.allowsInteractiveDismissal || entry.id == modal) && !schedule.isBlocked(entry.id, by: modal) && isMounted(entry)
        }
        switch (hostWindow === window && host.exposure.acceptsInput, reached) {
        case (true, let entry?) where !entry.request.isInWindow && panels.panel(entry.panel).map({ panel in panel.panelWindow.map(panel.overlays.handlesEscape) == true }) == true: return true
        case (true, let entry?):
            escape(entry.id)
            return true
        case (_, _): return false
        }
    }

    func owns(_ target: NSWindow, from host: NSWindow) -> Bool { hostWindow === host && panels.owns(target) }

    // --- [PANELS]

    func members(of panel: Overlay.Presentation.ID) -> [OverlaySchedule.Entry] { schedule.entries.filter { $0.panel == panel && !$0.request.isInWindow } }

    // --- [RECEIVING]

    private func send(_ input: OverlaySchedule.Input) { send([input]) }

    func send(_ inputs: [OverlaySchedule.Input]) {
        switch inbox {
        case .some: inbox?.append(contentsOf: inputs)
        case nil:
            inbox = ArraySlice(inputs)
            drain()
        }
    }

    private func drain() {
        let turn = inbox?.prefix(inputsPerTurn).count ?? 0
        sequence(state: self) { $0.inbox?.popFirst() }.prefix(inputsPerTurn).forEach(receive)
        switch inbox {
        case let rest? where rest.isEmpty: inbox = nil
        case let rest?:
            inbox = turn > rest.count ? ArraySlice(Array(rest)) : rest
            Task { [weak self] in self?.drain() }
        case nil: ()
        }
    }

    private func receive(_ input: OverlaySchedule.Input) {
        let effects =
            switch input {
            case .presented(let id) where schedule.entries[id: id].map(isMounted) != true: [OverlaySchedule.Effect]()
            default: schedule.receive(input, at: epoch.duration(to: clock.now))
            }
        let entries = schedule.entries
        entries.forEach { entry in
            presentations[entry.id]?.enter(entry.phase)
            presentations[entry.id]?.isEscapeArmed = entry.isEscapeArmed
        }
        Dictionary(grouping: entries.lazy.filter(\.isLive), by: \.overlay.lane.id).values.forEach { peers in
            peers.reversed().enumerated().forEach { depth, entry in presentations[entry.id]?.depth = depth }
        }
        let queued = schedule.waiting.sorted { first, second in first.position < second.position }
        let shown = Dictionary(grouping: chain(entries.lazy.map(\.request), queued), by: \.overlay.lane.id).mapValues { rows in rows.compactMap { presentations[$0.id] } }
        Set(lanes.keys).union(shown.keys).forEach { contents(of: $0).show(shown[$0] ?? []) }
        draw(entries.elements)
        effects.forEach(perform)
        let attached = schedule.host.isAttached
        panels.update(schedule.entries.lazy.filter { attached && !$0.request.isInWindow }, sharing: schedule.sharesPanel)
        schedule(wakeAt: schedule.deadline)
    }

    private func isMounted(_ entry: OverlaySchedule.Entry) -> Bool { schedule.host.isAttached && entry.isLive && (entry.request.isInWindow || panels.panel(entry.panel) != nil) }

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
            let entries = self?.schedule.entries ?? []
            self?.send(completions.filter { entries[id: $0.0]?.slot == $0.1 }.map { id, _, arriving in arriving ? .presented(id) : .removed(id) })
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
                isLeaving: !entry.isLive, panel: isInPanel ? entry.panel : nil)
        }
    }

    private func perform(_ effect: OverlaySchedule.Effect) {
        switch effect {
        case .confirmClose(let id, let reason): presentations[id]?.confirmClose(reason) { [weak self] closes in self?.send(.answer(id, reason, closes: closes)) }
        case .announce(let id): (presentations[id]?.takeAnnouncement(in: scope.locale)).map { AccessibilityNotification.Announcement($0) }?.post()
        case .announceEscape: AccessibilityNotification.Announcement(AttributedString(localized: .pressEscapeAgainToDismiss)).post()
        case .publish(let event):
            broadcast.yield(event)
            switch event {
            case .presented(let id, _): presentations[id]?.shown.resolve(true)
            case .finished(let id, _, let reason): presentations.removeValue(forKey: id)?.enter(.finished(reason))
            case .invalidated:
                broadcast.finish()
                nextRoot.take()?.resolve(nil)
            case .attached, .detached, .answered, .reserved, .released: ()
            }
        }
    }

    private func schedule(wakeAt deadline: Duration?) {
        switch deadline {
        case wake?.deadline: ()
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

extension OverlaySchedule.Input {
    fileprivate var host: OverlaySchedule.Host? {
        switch self {
        case .host(let host): host
        default: nil
        }
    }
}
