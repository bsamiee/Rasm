internal import Algorithms
internal import CasePaths
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct OverlaySchedule: Sendable {
    private(set) var entries: IdentifiedArrayOf<Entry> = []
    private(set) var waiting: IdentifiedArrayOf<Request> = []
    private(set) var reservations: IdentifiedArrayOf<Overlay.Reservation> = []
    private(set) var host = Host()
    private(set) var queues: [Overlay.Queue.ID: Overlay.Queue] = [:]
    private(set) var isInvalidated = false

    private var expanded: Set<Overlay.Queue.ID> = []
    private var unfolded: Set<Group> = []
    private var refills: [Scope: Budget] = [:]
    private var time: Duration = .zero
    private var nextPosition: UInt64 = 0
}

// --- [HOST]

extension OverlaySchedule {
    enum Exposure: Hashable, Sendable {
        case hidden
        case visible(acceptsInput: Bool, activity: RenderActivity)

        var isVisible: Bool { self != .hidden }
        var acceptsInput: Bool { isReadable(requiringInput: true) }

        func isReadable(requiringInput: Bool = false) -> Bool {
            switch self {
            case .hidden: false
            case .visible(let input, let activity): !activity.isPaused && (input || !requiringInput)
            }
        }
    }

    struct Host: Equatable, Sendable {
        var isAttached = false
        var exposure = Exposure.hidden
        var isSuspended = false

        fileprivate var promotes: Bool { isAttached && exposure.isReadable() && !isSuspended }
    }
}

// --- [REQUESTS]

extension OverlaySchedule {
    struct Request: Identifiable, Equatable, Sendable {
        let id: Overlay.Presentation.ID
        let overlay: Overlay
        fileprivate var budget: Budget?
        fileprivate(set) var replaces: Overlay.Presentation.ID?
        var parent: Overlay.Presentation.ID?
        var animated = true
        fileprivate(set) var position: UInt64 = 0
        fileprivate(set) var eligibleAt: Duration = .zero
        fileprivate var isReadingHeld = false
        fileprivate var awaitsAnnouncement: Bool
        fileprivate var holdsAutomaticTimeout = false

        init(
            id: Overlay.Presentation.ID = Overlay.Presentation.ID(), _ overlay: Overlay, replaces: Overlay.Presentation.ID? = nil, parent: Overlay.Presentation.ID? = nil, animated: Bool = true,
            announces: Bool = false
        ) {
            (self.id, self.overlay, self.replaces, self.parent, self.animated) = (id, overlay, replaces, parent, animated)
            awaitsAnnouncement = announces || overlay.announcement != nil
            renew()
        }

        var isInWindow: Bool { overlay.placement.isInWindow }
        fileprivate var scope: Scope { Scope(queue: overlay.queue.id, parent: parent) }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

        fileprivate mutating func renew() { budget = overlay.timeout.map(Budget.paused) }
        fileprivate mutating func holdTimeout(_ isHeld: Bool) { holdsAutomaticTimeout = isHeld && overlay.observesTimeout }
    }

    fileprivate struct Scope: Hashable {
        let queue: Overlay.Queue.ID
        let parent: Overlay.Presentation.ID?
    }

    @CasePathable @dynamicMemberLookup fileprivate enum Budget {
        case paused(Duration)
        case running(until: Duration)

        func hasExpired(at now: Duration) -> Bool { self.running.map { $0 <= now } == true }

        func switched(on runs: Bool, at now: Duration) -> Self {
            switch (self, runs) {
            case (.paused(let duration), true): .running(until: now + duration)
            case (.running(let deadline), false): .paused(max(.zero, deadline - now))
            case (.paused, false), (.running, true): self
            }
        }
    }
}

// --- [ENTRIES]

extension OverlaySchedule {
    enum Slot {}

    struct Entry: Identifiable, Equatable, Sendable {
        fileprivate struct DisplayState: Equatable {
            var isPresented = false
            var isHovered = false
            var exposure = Exposure.hidden
            var isEscapeArmed = false
            var closing: DismissReason?
            var closesAnimated = true
        }

        fileprivate struct Departure: Equatable {
            let reason: Overlay.EndReason?
            let animated: Bool
            var replacementTransition: Overlay.ReplacementTransition?

            var isRefilled: Bool { replacementTransition == nil && (reason == nil || reason == .replaced) }
        }

        @CasePathable @dynamicMemberLookup fileprivate enum Stage: Equatable {
            case live(DisplayState)
            case leaving(Departure)
        }

        fileprivate(set) var request: Request
        let slot: Tagged<Slot, UUID>
        let sharedPanel: Overlay.Presentation.ID?
        fileprivate var stage = Stage.live(DisplayState())
        fileprivate var panelExposure: Exposure?

        var id: Overlay.Presentation.ID { request.id }
        var panel: Overlay.Presentation.ID { sharedPanel ?? id }
        var exposure: Exposure { displayState?.exposure ?? .hidden }
        var isReachable: Bool { exposure.acceptsInput && overlay.interaction.acceptsInput }
        var takesEscape: Bool { isReachable && (overlay.allowsInteractiveDismissal || overlay.interaction.is(\.modal) || displayState?.closing != nil) }
        var overlay: Overlay { request.overlay }
        var isLive: Bool { displayState != nil }
        var awaitsPresentation: Bool { displayState?.isPresented == false }
        var isAnimated: Bool { replacementTransition != .cut && (stage.leaving?.animated ?? request.animated) }

        var replacementTransition: Overlay.ReplacementTransition? {
            switch stage {
            case .live: request.replaces.map { _ in overlay.replacementTransition }
            case .leaving(let departure): departure.replacementTransition
            }
        }

        var isEscapeArmed: Bool { displayState?.isEscapeArmed == true }

        var phase: Overlay.Phase {
            switch stage {
            case .live(let displayState): displayState.closing.map(Overlay.Phase.confirmingClose) ?? (displayState.isPresented ? .presented : .presenting)
            case .leaving(let departure): departure.reason.map(Overlay.Phase.dismissing) ?? .queued
            }
        }

        fileprivate var displayState: DisplayState? {
            get { stage.live }
            set { stage = newValue.map(Stage.live) ?? stage }
        }

        fileprivate var occupiesSlot: Bool { isLive || replacementTransition != nil }

        fileprivate func rank(in queues: [Overlay.Queue.ID: Overlay.Queue]) -> (Overlay.Level, UInt64) { (queues[overlay.queue.id]?.level ?? overlay.queue.level, request.position) }
    }

    fileprivate enum Group: Hashable {
        case window(Overlay.Level, UnitPoint)
        case inline(Overlay.Queue.ID)
        case panel(Overlay.Presentation.ID)
    }
}

// --- [EVENTS]

extension OverlaySchedule {
    @CasePathable @dynamicMemberLookup enum Input: Sendable {
        case submit(Request)
        case host(Host)
        case presented(Overlay.Presentation.ID)
        case removed(Overlay.Presentation.ID)
        case terminated([Overlay.Presentation.ID], Overlay.EndReason)
        case exposed(Overlay.Presentation.ID, Exposure)
        case hovered(Overlay.Presentation.ID, Bool)
        case unfolded(Overlay.Presentation.ID, Bool)
        case readingHeld(Overlay.Presentation.ID, Bool)
        case automaticTimeoutHeld(Overlay.Presentation.ID, Bool)
        case renewed(Overlay.Presentation.ID)
        case escape(Overlay.Presentation.ID?)
        case disarm(Overlay.Presentation.ID)
        case dismiss(Overlay.Presentation.ID, DismissReason, animated: Bool)
        case reply(Overlay.Presentation.ID)
        case dismissUnlessReplaced(Overlay.Presentation.ID)
        case answer(Overlay.Presentation.ID, DismissReason, closes: Bool)
        case withdraw(Overlay.Presentation.ID, animated: Bool)
        case dismissAll(Overlay.Reach, in: Overlay.Queue.ID?, animated: Bool)
        case configure(Overlay.Queue)
        case expand(Overlay.Queue.ID)
        case reserve(Overlay.Reservation)
        case release(Overlay.Reservation.ID)
        case wake
        case invalidate

        enum Refresh { case queue, cards }

        var replyID: Overlay.Presentation.ID? { self[case: \.reply] ?? self[case: \.answer].flatMap { id, reason, closes in reason == .programmatic && closes ? id : nil } }

        func refresh(entriesChanged: Bool, wakeDue: Bool) -> Refresh? {
            switch self {
            case .submit: entriesChanged ? .cards : .queue
            case .presented, .exposed, .hovered, .unfolded, .readingHeld, .automaticTimeoutHeld, .renewed, .disarm: wakeDue ? .cards : nil
            case .host, .removed, .terminated, .escape, .dismiss, .reply, .dismissUnlessReplaced, .answer, .withdraw, .dismissAll, .configure, .expand, .reserve, .release, .wake, .invalidate: .cards
            }
        }
    }

    enum Effect: Hashable, Sendable {
        case confirmClose(Overlay.Presentation.ID, DismissReason)
        case announce(Overlay.Presentation.ID)
        case announceEscape
        case publish(Overlay.Event)
    }
}

// --- [READING]

extension OverlaySchedule {
    var acceptsInput: Bool { host.exposure.acceptsInput }
    var modal: Entry? { modal(uncovering: nil) }
    var backdropOwner: Entry? { modal ?? frontmost { $0.isLive && $0.overlay.interaction.backdrop != nil } ?? frontmost { $0.overlay.interaction.backdrop != nil } }

    var topInteractive: Entry? { entries.last(where: \.takesEscape) }

    var deadline: Duration? {
        let budgets = chain(entries.lazy.compactMap(\.request.budget), refills.values)
        let admissions = waiting.lazy.filter { $0.eligibleAt > time && canAdmit($0) }
        return chain(budgets.lazy.compactMap(\.running), admissions.map(\.eligibleAt)).min()
    }

    var heldBack: [Overlay.Queue.ID: Int] {
        let ready = waiting.lazy.filter { $0.replaces == nil && $0.eligibleAt <= time && isEligible($0) }
        let held = Dictionary(grouping: ready, by: \.scope).compactMap { scope, peers -> (Overlay.Queue.ID, Int)? in
            let slots = occupancy(in: scope)
            let count = peers.count { slots.isFull(in: queue($0.overlay.queue)) }
            return count > 0 ? (scope.queue, count) : nil
        }
        return Dictionary(held, uniquingKeysWith: +)
    }

    func isBlocked(_ id: Overlay.Presentation.ID, by modal: Overlay.Presentation.ID?) -> Bool {
        modal.map { modal in id != modal && entries[id: id].map { descends($0.request, from: modal) } != true } ?? false
    }

    func modal(uncovering covered: Overlay.Presentation.ID?) -> Entry? { frontmost { $0.isLive && $0.overlay.interaction.is(\.modal) && $0.id != covered } }
    func configured(_ stated: Overlay.Queue) -> Overlay.Queue { queues[stated.id] ?? stated }

    func queue(_ stated: Overlay.Queue) -> Overlay.Queue {
        var queue = configured(stated)
        queue.capacity = expanded.contains(queue.id) ? max(queue.capacity, queue.expandedCapacity ?? 0) : queue.capacity
        return queue
    }

    private func frontmost(where includes: (Entry) -> Bool) -> Entry? { host.isAttached ? entries.last { $0.request.isInWindow && includes($0) } : nil }

    private func descends(_ request: Request, from owner: Overlay.Presentation.ID) -> Bool {
        sequence(first: request) { $0.parent.flatMap { entries[id: $0]?.request } }.contains { $0.parent == owner }
    }

    private func admits(_ scope: Scope) -> Bool { host.promotes && scope.parent.map { entries[id: $0]?.isLive == true } ?? true }
    private func isEligible(_ request: Request) -> Bool { admits(request.scope) && !reservations.contains { $0.queue.id == request.overlay.queue.id && $0.priority > request.overlay.priority } }
    private func canAdmit(_ request: Request) -> Bool { (request.replaces != nil || refills[request.scope] == nil) && isEligible(request) }

    private func sharedPanel(for request: Request) -> Overlay.Presentation.ID? {
        switch (request.overlay.placement, configured(request.overlay.queue).panels) {
        case (.panel, .shared):
            entries.first { entry in
                entry.sharedPanel != nil && entry.request.scope == request.scope && entry.overlay.placement == request.overlay.placement
                    && entry.overlay.interaction.acceptsInput == request.overlay.interaction.acceptsInput
            }?.sharedPanel ?? request.id
        case (.window, _), (.inline, _), (.panel, .separate): nil
        }
    }

    private func group(of entry: Entry) -> Group {
        switch entry.overlay.placement {
        case .window(let point): .window(configured(entry.overlay.queue).level, point)
        case .inline: .inline(entry.overlay.queue.id)
        case .panel: .panel(entry.panel)
        }
    }

    private func exceedsItsCapacity(_ id: Overlay.Queue.ID) -> Bool {
        let shown = entries.elements.filter { $0.isLive && $0.overlay.queue.id == id }
        return shown.first.map { shown.count > configured($0.overlay.queue).capacity } == true || waiting.contains { $0.overlay.queue.id == id && $0.eligibleAt <= time }
    }

    private struct Occupancy {
        var occupied: Int
        let departing: Int
        var weakest: Entry?

        func count(in queue: Overlay.Queue) -> Int { occupied + (queue.waitsForDeparture ? departing : 0) }
        func isFull(in queue: Overlay.Queue) -> Bool { count(in: queue) >= queue.capacity }
    }

    private func occupancy(in scope: Scope) -> Occupancy {
        let cards = entries.lazy.filter { $0.request.scope == scope }
        let occupied = Set(cards.filter(\.occupiesSlot).map(\.slot)).count
        return Occupancy(occupied: occupied, departing: Set(cards.map(\.slot)).count - occupied)
    }

    private func replaceable(_ id: Overlay.Presentation.ID) -> Entry? { entries[id: id].flatMap { $0.isLive ? $0 : nil } }
}

// --- [DISPATCH]

extension OverlaySchedule {
    mutating func receive(_ input: Input, at now: Duration) -> [Effect] {
        time = max(time, now)
        let (top, accepted) = (topInteractive?.id, acceptsInput)
        let effects = apply(input) + settle()
        let isReached = topInteractive?.id == top && accepted == acceptsInput
        return effects + (isReached ? [] : top.map { disarm($0) } ?? [])
    }

    private mutating func apply(_ input: Input) -> [Effect] {
        switch input {
        case .configure(let queue):
            queues[queue.id] = queue
            entries.sort { [queues] first, second in first.rank(in: queues) < second.rank(in: queues) }
            return []
        case .submit(let request) where isInvalidated: return [finished(request, .invalidated)]
        case _ where isInvalidated: return []
        case .submit(let request) where request.parent.map({ entries[id: $0]?.isLive != true }) == true: return [finished(request, .ownerReleased)]
        case .submit(let request): return enqueue(request)
        case .host(let next): return enter(next)
        case .presented(let id):
            let presented = entries[id: id].flatMap { $0.awaitsPresentation ? $0.request : nil }
            entries[id: id]?.displayState?.isPresented = true
            return presented.map { [.publish(.presented(id, in: $0.overlay.queue))] } ?? []
        case .removed(let id): return remove(id)
        case .terminated(let ids, let reason): return ids.flatMap { withdraw($0, reason: reason, animated: false) + remove($0) }
        case .exposed(let id, let exposure):
            entries[id: id]?.panelExposure = exposure
            return []
        case .hovered(let id, let isHovered):
            entries[id: id]?.displayState?.isHovered = isHovered
            return []
        case .unfolded(let id, let isOpen):
            switch entries[id: id].map(group(of:)) {
            case let group?: unfolded[contains: group] = isOpen
            case nil: return []
            }
            return []
        case .readingHeld(let id, let isHeld):
            entries[id: id]?.request.isReadingHeld = isHeld
            waiting[id: id]?.isReadingHeld = isHeld
            return []
        case .automaticTimeoutHeld(let id, let isHeld):
            entries[id: id]?.request.holdTimeout(isHeld)
            waiting[id: id]?.holdTimeout(isHeld)
            return []
        case .renewed(let id):
            entries[id: id]?.request.renew()
            waiting[id: id]?.renew()
            return []
        case .escape(let id): return escape(id ?? topInteractive?.id)
        case .disarm(let id): return disarm(id)
        case .dismiss(let id, let reason, let animated): return dismiss(id, reason: reason, animated: animated)
        case .reply(let id): return dismiss(id, reason: .programmatic)
        case .dismissUnlessReplaced(let id): return waiting.contains { $0.replaces == id } ? [] : dismiss(id, reason: .programmatic)
        case .answer(let id, let reason, let closes): return entries[id: id]?.displayState?.closing == reason ? answer(id, reason: reason, closes: closes) : []
        case .withdraw(let id, let animated): return withdraw(id, reason: .dismissed(.programmatic), animated: animated)
        case .dismissAll(let reach, let queue, let animated): return dismissAll(reach, in: queue, animated: animated)
        case .expand(let queue):
            expanded.insert(queue)
            return []
        case .reserve(let reservation): return reserve(reservation)
        case .release(let id): return reservations.remove(id: id).map { [.publish(.released($0))] } ?? []
        case .wake: return entries.elements.filter { $0.request.budget?.hasExpired(at: time) == true }.flatMap { depart($0.id, by: .init(reason: .timedOut, animated: true)) }
        case .invalidate: return invalidate() + [.publish(.invalidated)]
        }
    }

    private mutating func enter(_ next: Host) -> [Effect] {
        let previous = exchange(&host, with: next)
        switch (previous.isAttached, host.isAttached) {
        case (false, true): return [.publish(.attached)]
        case (true, false):
            unfolded.removeAll()
            entries.ids.forEach { id in
                entries[id: id]?.panelExposure = nil
                entries[id: id]?.request.holdTimeout(true)
            }
            return [.publish(.detached)]
        case (true, true), (false, false): return []
        }
    }

    private mutating func reserve(_ reservation: Overlay.Reservation) -> [Effect] {
        reservations.updateOrAppend(reservation)
        let outranked = entries.elements.filter { $0.overlay.queue.id == reservation.queue.id && $0.overlay.priority < reservation.priority }
        return outranked.flatMap { depart($0.id, by: .init(reason: .replaced, animated: true)) } + [.publish(.reserved(reservation))]
    }
}

// --- [DISMISSAL]

extension OverlaySchedule {
    private mutating func dismissAll(_ reach: Overlay.Reach, in queue: Overlay.Queue.ID?, animated: Bool) -> [Effect] {
        let includes = { (request: Request) in queue.map { $0 == request.overlay.queue.id } ?? true }
        switch reach {
        case .frontmost: return entries.last { $0.isLive && includes($0.request) }.map { dismiss($0.id, reason: .programmatic, animated: animated) } ?? []
        case .presented, .everything:
            let queued = reach == .everything ? waiting.filter(includes).ids : []
            let shown = entries.filter { (reach == .everything || $0.isLive) && includes($0.request) }.ids
            return chain(queued, shown).flatMap { withdraw($0, reason: .dismissed(.programmatic), animated: animated) }
        }
    }

    private mutating func dismiss(_ id: Overlay.Presentation.ID, reason: DismissReason, animated: Bool = true) -> [Effect] {
        switch entries[id: id] {
        case let entry? where reason.isInteractive && !(entry.overlay.allowsInteractiveDismissal && entry.isReachable): return []
        case nil where reason.isInteractive: return []
        case let entry? where entry.displayState?.closing != nil && reason != .closed: return []
        case let entry? where entry.isLive && entry.overlay.shouldClose != nil && reason != .closed:
            entries[id: id]?.displayState?.closing = reason
            entries[id: id]?.displayState?.closesAnimated = animated
            return [.confirmClose(id, reason)]
        case .some, nil: return withdraw(id, reason: .dismissed(reason), animated: animated)
        }
    }

    private mutating func answer(_ id: Overlay.Presentation.ID, reason: DismissReason, closes: Bool) -> [Effect] {
        let animated = entries[id: id]?.displayState?.closesAnimated == true
        entries[id: id]?.displayState?.closing = nil
        entries[id: id]?.displayState?.isEscapeArmed = false
        return [.publish(.answered(id, reason, closes: closes))] + (closes ? depart(id, by: .init(reason: .dismissed(reason), animated: animated)) : [])
    }

    private mutating func escape(_ id: Overlay.Presentation.ID?) -> [Effect] {
        switch id.flatMap({ entries[id: $0] }) {
        case let entry? where !entry.isReachable || !entry.overlay.allowsInteractiveDismissal || entry.displayState?.closing != nil: return []
        case let entry? where entry.overlay.escapeHint != nil && !entry.isEscapeArmed:
            entries.filter(\.isEscapeArmed).ids.forEach { entries[id: $0]?.displayState?.isEscapeArmed = false }
            entries[id: entry.id]?.displayState?.isEscapeArmed = true
            return [.announceEscape]
        case let entry?: return dismiss(entry.id, reason: .escape)
        case nil: return []
        }
    }

    private mutating func disarm(_ id: Overlay.Presentation.ID) -> [Effect] {
        entries[id: id]?.displayState?.isEscapeArmed = false
        return []
    }
}

// --- [SUBMISSION]

extension OverlaySchedule {
    private mutating func enqueue(_ request: Request) -> [Effect] {
        let queued = request.replaces.flatMap { waiting[id: $0] }
        let displaced: Request?
        var admitted = request
        switch queued ?? request.replaces.flatMap(replaceable)?.request {
        case let target? where target.scope == request.scope:
            admitted.replaces = queued == nil ? target.id : target.replaces
            admitted.position = target.position
            displaced = queued ?? waiting.first { $0.replaces == target.id }
        case _ where request.replaces != nil && request.overlay.requiresReplaced: return [finished(request, .replacementUnavailable)]
        case .some, nil:
            displaced = request.overlay.debounce.flatMap { debounce in waiting.first { $0.scope == request.scope && $0.replaces == nil && $0.overlay.debounce.map(\.key) == debounce.key } }
            admitted.replaces = nil
            admitted.position = displaced?.position ?? nextPosition
            nextPosition = max(nextPosition, admitted.position + 1)
        }
        admitted.eligibleAt = request.overlay.debounce.map { time + max($0.interval, request.overlay.delay) } ?? displaced?.eligibleAt ?? time + request.overlay.delay
        let replaced = displaced.map { withdraw($0.id, reason: .replaced) } ?? []
        insert(admitted)
        return replaced
    }

    private mutating func insert(_ request: Request) { waiting.insert(request, at: waiting.partitioningIndex { $0.position > request.position }) }

    private mutating func withdraw(_ id: Overlay.Presentation.ID, reason: Overlay.EndReason, animated: Bool = true) -> [Effect] {
        switch entries[id: id]?.stage {
        case nil: return waiting.remove(id: id).map { [finished($0, reason)] } ?? []
        case .leaving(let departure) where departure.reason == nil:
            entries[id: id]?.stage = .leaving(.init(reason: reason, animated: animated))
            return []
        case .leaving: return []
        case .live: return depart(id, by: .init(reason: reason, animated: animated))
        }
    }

    private func finished(_ request: Request, _ reason: Overlay.EndReason) -> Effect { .publish(.finished(request.id, in: request.overlay.queue, reason)) }
}

// --- [DEPARTURES]

extension OverlaySchedule {
    private var requests: some Sequence<Request> { chain(waiting, entries.reversed().lazy.map(\.request)) }

    private mutating func depart(_ id: Overlay.Presentation.ID, by departure: Entry.Departure) -> [Effect] {
        replaceable(id).map { entry in
            let orphaned = retire(requests.filter { descends($0, from: id) }, .ownerReleased)
            let abandoned = abandonReplacement(of: entry)
            releaseSlot(of: entry.request, isRefilled: departure.isRefilled) { $0.entries[id: id]?.stage = .leaving(departure) }
            entries[id: id]?.request.budget = entry.request.budget?.switched(on: false, at: time)
            return orphaned + abandoned
        } ?? []
    }

    private mutating func abandonReplacement(of entry: Entry) -> [Effect] {
        switch waiting.first(where: { $0.replaces == entry.id }) {
        case let successor? where successor.overlay.requiresReplaced: return withdraw(successor.id, reason: .replacementUnavailable)
        case let successor?:
            waiting[id: successor.id]?.replaces = nil
            return []
        case nil: return []
        }
    }

    private mutating func remove(_ id: Overlay.Presentation.ID) -> [Effect] {
        entries[id: id].flatMap { entry in entry.stage.leaving.map { (entry.request, $0) } }.map { request, departure in
            releaseSlot(of: request, isRefilled: departure.isRefilled) { $0.entries.remove(id: id) }
            switch departure.reason {
            case let reason?: return [finished(request, reason)]
            case nil:
                var waiting = request
                waiting.replaces = nil
                insert(waiting)
                return []
            }
        } ?? []
    }

    private mutating func releaseSlot(of request: Request, isRefilled: Bool, _ release: (inout Self) -> Void) {
        let (scope, queue) = (request.scope, queue(request.overlay.queue))
        let full = !isRefilled && queue.refillDelay > .zero && refills[scope] == nil && occupancy(in: scope).isFull(in: queue)
        release(&self)
        refills[scope] = full && !occupancy(in: scope).isFull(in: queue) ? .paused(queue.refillDelay) : refills[scope]
    }

    private mutating func invalidate() -> [Effect] {
        (host, isInvalidated) = (Host(), true)
        reservations.removeAll()
        return retire(requests, .invalidated)
    }

    private mutating func retire(_ requests: some Sequence<Request>, _ reason: Overlay.EndReason) -> [Effect] {
        requests.map { request in
            waiting.remove(id: request.id)
            let departure = entries.remove(id: request.id)?.stage.leaving
            return finished(request, departure?.reason ?? reason)
        }
    }
}

// --- [SETTLING]

extension OverlaySchedule {
    private mutating func settle() -> [Effect] {
        let stranded = entries.elements.filter { !$0.isLive && (!host.isAttached || ($0.request.isInWindow && !host.exposure.isVisible)) }.flatMap { remove($0.id) }
        expanded = expanded.filter { exceedsItsCapacity($0) }
        refills = refills.filter { !$0.value.hasExpired(at: time) }
        let promoted: [Effect] = OrderedDictionary(grouping: waiting, by: \.scope).elements.flatMap { scope, peers in peers.first.map { promote(peers, on: scope, in: queue($0.overlay.queue)) } ?? [] }
        refills = refills.compactMapKeyedValues { scope, budget in waiting.contains { $0.scope == scope && $0.replaces == nil } ? budget.switched(on: admits(scope), at: time) : nil }
        return stranded + promoted + read()
    }

    private mutating func promote(_ peers: [Request], on scope: Scope, in queue: Overlay.Queue) -> [Effect] {
        let latest = queue.arrival == .replacesOldest
        let (capacity, limit) = (max(1, queue.capacity), max(0, queue.waitingLimit))
        let superseded: [Effect] = latest && peers.count > capacity ? peers.filter { $0.replaces == nil }.dropLast(capacity).reversed().flatMap { withdraw($0.id, reason: .replaced) } : []
        let ordered: [Request] =
            switch queue.order {
            case .fifo: peers
            case .lifo: peers.reversed()
            case .priority: peers.sorted { first, next in first.overlay.priority > next.overlay.priority }
            }
        var slots = occupancy(in: scope)
        let promoted = ordered.flatMap { request -> [Effect] in waiting[id: request.id].flatMap { $0.eligibleAt <= time && canAdmit($0) ? $0 : nil }.map { admit($0, slots: &slots) } ?? [] }
        switch peers.count {
        case ...limit: return superseded + promoted
        default:
            let (remaining, reason): ([Request], Overlay.EndReason) = latest ? (peers.reversed(), .replaced) : (ordered, .overflowed)
            let pending = remaining.compactMap { waiting[id: $0.id] }.filter { $0.replaces == nil }
            return superseded + promoted + pending.dropFirst(limit).flatMap { withdraw($0.id, reason: reason) }
        }
    }

    private mutating func admit(_ request: Request, slots: inout Occupancy) -> [Effect] {
        let (scope, queue) = (request.scope, queue(request.overlay.queue))
        let occupied = slots.count(in: queue)
        switch request.replaces.map(replaceable) {
        case .some(let target?):
            present(request, in: &slots, slot: target.slot)
            return depart(target.id, by: .init(reason: .replaced, animated: request.animated, replacementTransition: request.overlay.replacementTransition))
        case .some(nil): return withdraw(request.id, reason: .replacementUnavailable)
        case nil where occupied > queue.capacity: return []
        case nil where occupied < queue.capacity:
            slots.occupied += 1
            present(request, in: &slots, slot: Tagged())
            refills[scope] = queue.refillDelay > .zero && !slots.isFull(in: queue) ? .paused(queue.refillDelay) : nil
            return []
        case nil:
            return displaced(by: request, in: queue, slots: &slots).map { displaced in
                let departed = depart(displaced.id, by: .init(reason: queue.arrival == .postponesWeaker ? nil : .replaced, animated: request.animated))
                present(request, in: &slots, slot: displaced.slot)
                return departed
            } ?? []
        }
    }

    private func displaced(by request: Request, in queue: Overlay.Queue, slots: inout Occupancy) -> Entry? {
        let shown = entries.lazy.filter { $0.request.scope == request.scope && $0.isLive }
        switch queue.arrival {
        case .waits: return nil
        case .replacesWeaker, .postponesWeaker:
            slots.weakest = slots.weakest ?? shown.min { first, second in (first.overlay.priority, second.request.position) < (second.overlay.priority, first.request.position) }
            return slots.weakest.flatMap { $0.overlay.priority < request.overlay.priority ? $0 : nil }
        case .replacesOldest: return shown.filter { $0.overlay.priority <= request.overlay.priority }.min { first, second in first.request.position < second.request.position }
        }
    }

    private mutating func present(_ request: Request, in slots: inout Occupancy, slot: Tagged<Slot, UUID>) {
        slots.weakest = nil
        var admitted = request
        admitted.holdTimeout(true)
        waiting.remove(id: request.id)
        let entry = Entry(request: admitted, slot: slot, sharedPanel: sharedPanel(for: request))
        let rank = entry.rank(in: queues)
        let index = entries.partitioningIndex { $0.rank(in: queues) > rank }
        entries.insert(entry, at: index)
    }

    private mutating func read() -> [Effect] {
        let modal = modal?.id
        let groups = OrderedDictionary(grouping: entries.lazy.filter(\.isLive), by: group(of:))
        unfolded.formIntersection(groups.keys)
        return groups.elements.flatMap { group, cards in
            let front = cards.last { !isBlocked($0.id, by: modal) }
            let folded = !unfolded.contains(group) && front.map { configured($0.overlay.queue).arrangement.collapsedStack != nil } == true
            func exposure(of entry: Entry) -> Exposure { host.isAttached && (!folded || entry.id == front?.id) && !isBlocked(entry.id, by: modal) ? entry.panelExposure ?? host.exposure : .hidden }
            let held = cards.contains { $0.request.isReadingHeld || ($0.displayState?.isHovered == true && exposure(of: $0).acceptsInput) }
            return cards.compactMap { entry -> Effect? in
                let visible = exposure(of: entry)
                let readable = visible.isReadable(requiringInput: entry.overlay.interaction.acceptsInput) && !host.isSuspended && entry.phase == .presented
                let spendsTime = readable && !held && !entry.request.holdsAutomaticTimeout
                var displayState = entry.displayState
                displayState?.exposure = visible
                displayState?.isHovered = visible.acceptsInput && entry.displayState?.isHovered == true
                displayState?.isEscapeArmed = visible.acceptsInput && entry.isEscapeArmed
                var updated = entry
                updated.displayState = displayState
                updated.request.budget = entry.request.budget?.switched(on: spendsTime, at: time)
                updated.request.awaitsAnnouncement = !readable && entry.request.awaitsAnnouncement
                entries[id: entry.id] = updated
                return readable && entry.request.awaitsAnnouncement ? .announce(entry.id) : nil
            }
        }
    }
}
