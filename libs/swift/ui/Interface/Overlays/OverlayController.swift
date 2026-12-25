internal import Accessibility
internal import Algorithms
public import AppKit
internal import Clocks
internal import Concurrency
public import Foundation
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension Overlay {
    @MainActor public struct Hold: ~Copyable {
        public let reservation: Reservation
        fileprivate let release: @MainActor @Sendable (UUID) -> Void

        deinit { Task { @MainActor [release, id = reservation.id] in release(id) } }

        public consuming func end() {
            release(reservation.id)
            discard self
        }
    }
}

@MainActor @Observable public final class OverlayController {
    struct Card: Identifiable, Equatable {
        let id: UUID
        let slot: UUID
        let band: Overlay.Band
        let placement: UnitPoint
        let isBlocked: Bool
    }

    struct Backdrop: Equatable {
        let id: UUID
        let style: Overlay.Backdrop
        let isLive: Bool
    }

    @Observable fileprivate final class LaneContents { var presentations: [Overlay.Presentation] = [] }

    // --- [SHOWN]

    private(set) var host = OverlaySchedule.Host()
    private(set) var cards: [Card] = []
    private(set) var modal: UUID?
    private(set) var backdrop: Backdrop?
    private(set) var consumesEscape = false

    // --- [HELD]

    @ObservationIgnored let scope = WindowScope()
    @ObservationIgnored private(set) weak var hostWindow: NSWindow?
    @ObservationIgnored private var root: UUID?
    @ObservationIgnored private var schedule = OverlaySchedule()
    @ObservationIgnored private var presentations: [UUID: Overlay.Presentation] = [:]
    @ObservationIgnored private var lanes: [Overlay.Lane: LaneContents] = [:]
    @ObservationIgnored private var panels: [UUID: SurfacePanel<OverlayPanelContent>] = [:]
    @ObservationIgnored private var departing: Set<UUID> = []
    @ObservationIgnored private var closing: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var inbox: [OverlaySchedule.Input] = []
    @ObservationIgnored private var wake: (deadline: Duration, task: Task<Void, Never>)?
    @ObservationIgnored private let broadcast = Broadcast<Overlay.Event>()
    @ObservationIgnored private let clock: AnyClock<Duration>
    @ObservationIgnored private let epoch: AnyClock<Duration>.Instant
    @ObservationIgnored private let spaceBinder: @MainActor @Sendable (NSWindow) -> Void
    @ObservationIgnored private let presenter: SurfacePanelPresenter

    public init(clock: any Clock<Duration> = ContinuousClock(), spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in }, presenter: SurfacePanelPresenter = .live) {
        self.clock = AnyClock(clock)
        epoch = self.clock.now
        (self.spaceBinder, self.presenter) = (spaceBinder, presenter)
    }

    isolated deinit {
        wake?.task.cancel()
        closing.values.forEach { $0.cancel() }
        send(.ownerReleased)
    }

    // --- [READING]

    public var isAttached: Bool { host.isAttached }

    public var isSuspended: Bool {
        get { host.isSuspended }
        set { enter { $0.isSuspended = newValue } }
    }

    public func presentations(in lane: Overlay.Lane) -> [Overlay.Presentation] { contents(of: lane).presentations }

    public func events() -> AsyncStream<Overlay.Event> { schedule.isInvalidated ? .finished : broadcast.stream() }

    func presentation(_ id: UUID) -> Overlay.Presentation? { presentations[id] }

    func isBlocked(_ id: UUID?) -> Bool { modal != nil && id.map { schedule.isBlocked($0, by: modal) } != false }

    func parent(_ origin: Overlay.Presentation?) -> UUID? { origin.flatMap { $0.controller === self ? $0.id : nil } }

    private func contents(of lane: Overlay.Lane) -> LaneContents {
        lanes[lane]
            ?? {
                let contents = LaneContents()
                lanes[lane] = contents
                return contents
            }()
    }

    // --- [PRESENTING]

    @discardableResult public func present<Content: View>(
        _ overlay: Overlay, replacing previous: Overlay.Presentation? = nil, from origin: Overlay.Presentation? = nil, animated: Bool = true,
        @ContentBuilder content: @escaping @MainActor () -> Content
    ) -> Overlay.Presentation {
        let presentation = Overlay.Presentation(overlay, controller: self)
        presentation.update(content)
        submit(presentation, replacing: previous, from: origin, animated: animated)
        return presentation
    }

    public func present<Output: Sendable, Content: View>(
        _ overlay: Overlay, replacing previous: Overlay.Presentation? = nil, from origin: Overlay.Presentation? = nil, @ContentBuilder content: @escaping @MainActor (Overlay.Reply<Output>) -> Content
    ) async -> Output? {
        let reply = Overlay.Reply<Output>(presentation: Overlay.Presentation(overlay, controller: self))
        reply.presentation.update { content(reply) }
        submit(reply.presentation, replacing: previous, from: origin, animated: true)
        let output = await reply.value()
        send(.withdraw(reply.presentation.id, animated: false))
        return output
    }

    private func submit(_ presentation: Overlay.Presentation, replacing previous: Overlay.Presentation?, from origin: Overlay.Presentation?, animated: Bool) {
        presentations[presentation.id] = presentation
        send(.submit(.init(id: presentation.id, presentation.overlay, replaces: previous?.id, parent: parent(origin), animated: animated)))
    }

    public func reserve(_ lane: Overlay.Lane, priority: Int = 0) -> Overlay.Hold {
        let reservation = Overlay.Reservation(lane: lane, priority: priority)
        send(.reserve(reservation))
        return Overlay.Hold(reservation: reservation) { [weak self] id in self?.send(.release(id)) }
    }

    // --- [DISMISSING]

    public func dismissAll(in lane: Overlay.Lane? = nil, animated: Bool = true) { send(.dismissAll(in: lane, animated: animated)) }

    public func invalidate() { send(.invalidate) }

    func dismiss(_ id: UUID, reason: DismissReason, animated: Bool = true) { send(.dismiss(id, reason, animated: animated)) }

    func dismissUnlessReplaced(_ id: UUID) { send(.dismissUnlessReplaced(id)) }

    func withdraw(_ id: UUID, animated: Bool) { send(.withdraw(id, animated: animated)) }

    // --- [INPUT]

    func mount(_ window: NSWindow?, exposure: OverlaySchedule.Exposure, from source: UUID) {
        switch root {
        case nil where window != nil, source:
            (root, hostWindow) = (window.map { _ in source }, window)
            enter { ($0.isAttached, $0.exposure) = (window != nil, exposure) }
        case nil, .some: break
        }
    }

    func enter(_ change: (inout OverlaySchedule.Host) -> Void) {
        var next = schedule.host
        change(&next)
        send(.host(next))
    }

    func escape(_ id: UUID? = nil) { send(.escape(id)) }

    func disarmEscape(_ id: UUID) { send(.disarm(id)) }

    func hover(_ isHovered: Bool, over id: UUID) { send(.hovered(id, isHovered)) }

    func expose(_ exposure: OverlaySchedule.Exposure, panel id: UUID) { send(.exposed(id, exposure)) }

    func holdReading(_ isHeld: Bool, of id: UUID) { send(.readingHeld(id, isHeld)) }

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
        hostWindow === host && panels.values.contains { panel in panel.panelWindow.map { $0.owns(target) || panel.overlays.owns(target, from: $0) } == true }
    }

    // --- [RECEIVING]

    private func send(_ input: OverlaySchedule.Input) {
        inbox.append(input)
        switch inbox.count {
        case 1:
            sequence(state: ()) { _ in self.inbox.first }.forEach { next in
                receive(next)
                inbox.removeFirst()
            }
        default: break
        }
    }

    private func receive(_ input: OverlaySchedule.Input) {
        let effects = schedule.receive(input, at: epoch.duration(to: clock.now))
        let ordered = schedule.ordered
        ordered.forEach { entry in
            presentations[entry.id]?.enter(entry.phase)
            presentations[entry.id]?.isEscapeArmed = entry.isEscapeArmed
        }
        let queued = schedule.waiting.sorted { $0.position < $1.position }.map { ($0.id, $0.overlay.lane) }
        let shown = Dictionary(grouping: ordered.map { ($0.id, $0.overlay.lane) } + queued, by: \.1).mapValues { rows in rows.compactMap { presentations[$0.0] } }
        Set(lanes.keys).union(shown.keys).forEach { contents(of: $0).presentations = shown[$0] ?? [] }
        draw(ordered)
        effects.forEach(perform)
        openPanels(schedule.entries.filter { !$0.request.isInWindow })
        schedule(wakeAt: schedule.deadline)
    }

    private func draw(_ ordered: [OverlaySchedule.Entry]) {
        let next = schedule.modal?.id
        let live = ordered.filter { schedule.host.isAttached && $0.isLive }.compactMap { entry in
            entry.overlay.placement.point.map { Card(id: entry.id, slot: entry.slot, band: entry.overlay.lane.band, placement: $0, isBlocked: schedule.isBlocked(entry.id, by: next)) }
        }
        let leaving = ordered.filter { !$0.isLive && $0.request.isInWindow && !departing.contains($0.id) }
        let arriving = ordered.filter { entry in entry.phase == .presenting && live.contains { $0.id == entry.id } && !cards.contains { $0.id == entry.id } }
        let changed = leaving + arriving
        departing = departing.union(leaving.map(\.id)).filter { schedule.entries[id: $0] != nil }
        let animation = changed.contains(where: \.isAnimated) ? scope.animation(changed.lazy.compactMap(\.overlay.animation).first) : nil
        withAnimation(animation, completionCriteria: .removed) {
            (cards, modal, host) = (live, next, schedule.host)
            backdrop = schedule.backdropOwner.flatMap { owner in owner.overlay.interaction.backdrop.map { Backdrop(id: owner.id, style: $0, isLive: owner.isLive) } }
            consumesEscape = next != nil || schedule.topInteractive?.overlay.allowsInteractiveDismissal == true
        } completion: { [weak self] in
            leaving.forEach { self?.send(.removed($0.id)) }
            arriving.forEach { self?.send(.presented($0.id)) }
        }
    }

    private func perform(_ effect: OverlaySchedule.Effect) {
        switch effect {
        case .confirmClose(let id, let reason): confirmClose(id, reason: reason)
        case .announce(let text): AccessibilityNotification.Announcement(text).post()
        case .announceEscape: AccessibilityNotification.Announcement(AttributedString(localized: "Press Escape again to dismiss", bundle: .module)).post()
        case .publish(let event):
            broadcast.yield(event)
            switch event {
            case .finished(let id, _, let reason):
                closing.removeValue(forKey: id)?.cancel()
                presentations.removeValue(forKey: id)?.enter(.finished(reason))
            case .invalidated: broadcast.finish()
            case .attached, .detached, .presented, .answered, .reserved, .released: break
            }
        }
    }

    private func confirmClose(_ id: UUID, reason: DismissReason) {
        let shouldClose = presentations[id]?.overlay.shouldClose
        closing[id] = Task { @MainActor [weak self] in
            let closes = await shouldClose?(reason) ?? true
            (Task.isCancelled ? nil : self)?.send(.answer(id, reason, closes: closes))
        }
    }

    private func schedule(wakeAt deadline: Duration?) {
        switch deadline {
        case wake?.deadline: break
        default:
            wake?.task.cancel()
            wake = deadline.map { deadline in
                let task = Task { @MainActor [weak self, clock, instant = epoch.advanced(by: deadline)] in
                    switch await Result(catching: { () async throws(any Error) in try await clock.sleep(until: instant) }) {
                    case .success:
                        self?.wake = nil
                        self?.send(.wake)
                    case .failure: break
                    }
                }
                return (deadline, task)
            }
        }
    }

    // --- [PANELS]

    private func openPanels(_ entries: [OverlaySchedule.Entry]) {
        let shown = Dictionary(uniqueKeysWithValues: entries.filter { _ in schedule.host.isAttached }.map { ($0.id, $0) })
        panels.filter { shown[$0.key] == nil }.forEach { id, panel in
            panels[id] = nil
            panel.onDismiss = nil
            panel.dismiss(animated: false)
        }
        entries.compactMap { shown[$0.id] }.forEach { entry in
            switch (entry.phase, panels[entry.id]) {
            case (.dismissing, let panel?): panel.dismiss(reason: entry.dismissReason, animated: entry.isAnimated)
            case (.dismissing, nil): send(.removed(entry.id))
            case (_, let panel): (panel?.isPresented == true ? nil : panel ?? makePanel(for: entry)).map { show($0, entry) }
            }
        }
    }

    private func show(_ panel: SurfacePanel<OverlayPanelContent>, _ entry: OverlaySchedule.Entry) {
        switch entry.overlay.placement {
        case .panel(_, let placement): panel.show(at: placement)
        case .window: break
        }
    }

    private func makePanel(for entry: OverlaySchedule.Entry) -> SurfacePanel<OverlayPanelContent>? {
        switch (entry.overlay.placement, presentations[entry.id]) {
        case (.panel(let base, _), let presentation?):
            let id = entry.id
            let nested = OverlayController(clock: clock, spaceBinder: spaceBinder, presenter: presenter)
            let transition: SurfaceTransitionConfiguration? = entry.isAnimated ? nil : .instant
            let panel = SurfacePanel(profile: base.admitting(entry.overlay), transitionConfiguration: transition, overlays: nested, spaceBinder: spaceBinder, presenter: presenter) { [weak self] in
                OverlayPanelContent(presentation: presentation, controller: self)
            }
            panel.inheritedScope = scope
            panel.focusOwner = hostWindow.flatMap { host in NSApp.keyWindow.flatMap { $0 === host || owns($0, from: host) ? $0 : nil } }
            panel.onPresented = { [weak self] in self?.send(.presented(id)) }
            panel.onInteractiveDismissRequest = { [weak self] reason in reason == .escape ? self?.escape(id) : self?.dismiss(id, reason: reason) }
            panel.onDismiss = { [weak self] reason in
                self?.panels[id]?.overlays.invalidate()
                self?.panels[id] = nil
                self?.dismiss(id, reason: .closed, animated: false)
                self?.send(.removed(id))
            }
            panels[id] = panel
            return panel
        case (.window, _), (.panel, nil): return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Overlay.Presentation: Equatable { public nonisolated static func == (lhs: Overlay.Presentation, rhs: Overlay.Presentation) -> Bool { lhs === rhs } }

extension Sequence where Element == OverlayController {
    @MainActor public var front: OverlayController? {
        let active = [NSApp.keyWindow, NSApp.mainWindow].lazy.compacted().map { window in sequence(first: window) { $0.parent ?? $0.sheetParent }.reduce(window) { _, owner in owner } }
        return chain(active, NSApp.orderedWindows).lazy.compactMap { window in first { $0.hostWindow === window } }.first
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

extension PanelProfile {
    fileprivate func admitting(_ overlay: Overlay) -> Self {
        var profile = self
        let acceptsInput = overlay.interaction.acceptsInput
        profile.ignoresMouseEvents = ignoresMouseEvents || !acceptsInput
        (profile.allowsKeyWindow, profile.allowsMainWindow, profile.activatesApplication) = (allowsKeyWindow && acceptsInput, allowsMainWindow && acceptsInput, activatesApplication && acceptsInput)
        profile.dismissal = overlay.allowsInteractiveDismissal ? dismissal : .manual
        return profile
    }
}
