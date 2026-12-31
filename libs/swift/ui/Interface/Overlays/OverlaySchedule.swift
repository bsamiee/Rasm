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
    private(set) var lanes: [Overlay.Lane.ID: Overlay.Lane] = [:]
    private(set) var isInvalidated = false

    private var expanded: Set<Overlay.Lane.ID> = []
    private var unfolded: Set<Group> = []
    private var refills: [Route: Budget] = [:]
    private var time: Duration = .zero
    private var nextPosition: UInt64 = 0
}

// --- [HOST]

extension OverlaySchedule {
    enum Exposure: Hashable, Sendable {
        case hidden
        case visible(acceptsInput: Bool, activity: RenderActivity)

        var isVisible: Bool { self != .hidden }
        var acceptsInput: Bool { state.acceptsInput && isReadable }
        var isReadable: Bool { !state.activity.isPaused }

        private var state: (acceptsInput: Bool, activity: RenderActivity) {
            switch self {
            case .hidden: (false, .paused)
            case .visible(let acceptsInput, let activity): (acceptsInput, activity)
            }
        }
    }

    struct Host: Equatable, Sendable {
        var isAttached = false
        var exposure = Exposure.hidden
        var isSuspended = false

        fileprivate var promotes: Bool { isAttached && exposure.isReadable && !isSuspended }
    }
}

// --- [REQUESTS]

extension OverlaySchedule {
    struct Request: Identifiable, Equatable, Sendable {
        let id: Overlay.Presentation.ID
        fileprivate(set) var overlay: Overlay
        fileprivate let fullTime: Duration?
        fileprivate(set) var replaces: Overlay.Presentation.ID?
        var parent: Overlay.Presentation.ID?
        var animated = true
        fileprivate(set) var position: UInt64 = 0
        fileprivate(set) var eligibleAt: Duration = .zero
        fileprivate var isReadingHeld = false
        fileprivate var awaitsAnnouncement: Bool
        fileprivate var holdsAutomaticTimeout: Bool?

        init(
            id: Overlay.Presentation.ID = Overlay.Presentation.ID(), _ overlay: Overlay, replaces: Overlay.Presentation.ID? = nil, parent: Overlay.Presentation.ID? = nil, animated: Bool = true,
            announces: Bool = false, holdsAutomaticTimeout: Bool? = nil
        ) {
            (self.id, self.overlay, self.replaces, self.parent, self.animated) = (id, overlay, replaces, parent, animated)
            (awaitsAnnouncement, self.holdsAutomaticTimeout) = (announces || overlay.announcement != nil, holdsAutomaticTimeout)
            fullTime = overlay.timeout
        }

        var isInWindow: Bool { overlay.placement.isInWindow }
        fileprivate var route: Route { Route(lane: overlay.lane.id, parent: parent) }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

        fileprivate mutating func holdTimeout(_ isHeld: Bool?) { holdsAutomaticTimeout = isHeld.flatMap { isHeld in holdsAutomaticTimeout.map { _ in isHeld } } }

        fileprivate func precedes(_ other: Self, in order: Overlay.Lane.Order) -> Bool {
            switch order {
            case .fifo: position < other.position
            case .lifo: position > other.position
            case .priority: (other.overlay.priority, position) < (overlay.priority, other.position)
            }
        }
    }

    fileprivate struct Route: Hashable {
        let lane: Overlay.Lane.ID
        let parent: Overlay.Presentation.ID?
    }

    @CasePathable @dynamicMemberLookup fileprivate enum Budget: Equatable {
        case paused(Duration)
        case running(until: Duration)

        func remaining(at now: Duration) -> Duration {
            switch self {
            case .paused(let duration): duration
            case .running(let deadline): max(.zero, deadline - now)
            }
        }

        func switched(on runs: Bool, at now: Duration) -> Self {
            switch (self, runs) {
            case (.paused(let duration), true): .running(until: now + duration)
            case (.running, false): .paused(remaining(at: now))
            case (.paused, false), (.running, true): self
            }
        }
    }
}

// --- [ENTRIES]

extension OverlaySchedule {
    enum Slot {}

    struct Entry: Identifiable, Equatable, Sendable {
        fileprivate struct Presence: Equatable {
            var isPresented = false
            var isHovered = false
            var isCovered = false
            var exposure = Exposure.hidden
            var isEscapeArmed = false
            var closing: DismissReason?
            var closesAnimated = true
            var budget: Budget?
        }

        fileprivate struct Departure: Equatable {
            let reason: Overlay.EndReason?
            let animated: Bool
            var handoff: Overlay.Handoff?

            var holdsSlot: Bool { handoff != nil }
            var isRefilled: Bool { !holdsSlot && (reason == nil || reason == .replaced) }
        }

        @CasePathable @dynamicMemberLookup fileprivate enum Stage: Equatable {
            case live(Presence)
            case leaving(Departure)
        }

        fileprivate(set) var request: Request
        let slot: Tagged<Slot, UUID>
        let sharedPanel: Overlay.Presentation.ID?
        fileprivate var stage: Stage
        fileprivate var panelExposure: Exposure?

        fileprivate init(_ request: Request, slot: Tagged<Slot, UUID>, sharedPanel: Overlay.Presentation.ID?) {
            (self.request, self.slot, self.sharedPanel) = (request, slot, sharedPanel)
            stage = .live(Presence(budget: request.overlay.timeout.map(Budget.paused)))
        }

        var id: Overlay.Presentation.ID { request.id }
        var panel: Overlay.Presentation.ID { sharedPanel ?? id }
        var exposure: Exposure { presence?.exposure ?? .hidden }
        var isReachable: Bool { exposure.acceptsInput && overlay.interaction.acceptsInput }
        var takesEscape: Bool { isReachable && (overlay.allowsInteractiveDismissal || overlay.interaction.isModal || presence?.closing != nil) }
        var overlay: Overlay { request.overlay }
        var isLive: Bool { presence != nil }
        var awaitsPresentation: Bool { presence?.isPresented == false }
        var isAnimated: Bool { handoff != .cut && (stage.leaving?.animated ?? request.animated) }

        var handoff: Overlay.Handoff? {
            switch stage {
            case .live: request.replaces.map { _ in overlay.handoff }
            case .leaving(let departure): departure.handoff
            }
        }

        var isEscapeArmed: Bool { presence?.isEscapeArmed == true }
        var isCovered: Bool { presence?.isCovered == true }

        var phase: Overlay.Phase {
            switch stage {
            case .live(let presence): presence.closing.map(Overlay.Phase.confirmingClose) ?? (presence.isPresented ? .presented : .presenting)
            case .leaving(let departure): departure.reason.map(Overlay.Phase.dismissing) ?? .queued
            }
        }

        fileprivate var presence: Presence? {
            get { stage.live }
            set { stage = newValue.map(Stage.live) ?? stage }
        }

        fileprivate var occupiesSlot: Bool { stage.leaving?.holdsSlot ?? true }

        fileprivate func rank(in lanes: [Overlay.Lane.ID: Overlay.Lane]) -> (Overlay.Band, UInt64) { (lanes[overlay.lane.id]?.band ?? overlay.lane.band, request.position) }
    }

    fileprivate enum Group: Hashable {
        case window(Overlay.Band, UnitPoint)
        case inline(Overlay.Lane.ID)
        case panel(Overlay.Presentation.ID)
    }
}

// --- [EVENTS]

extension OverlaySchedule {
    enum Input: Sendable {
        case submit(Request)
        case host(Host)
        case presented(Overlay.Presentation.ID)
        case removed(Overlay.Presentation.ID)
        case terminated([Overlay.Presentation.ID], Overlay.EndReason)
        case exposed(Overlay.Presentation.ID, Exposure)
        case hovered(Overlay.Presentation.ID, Bool)
        case unfolded(Overlay.Presentation.ID, Bool)
        case readingHeld(Overlay.Presentation.ID, Bool)
        case automaticTimeoutHeld(Overlay.Presentation.ID, Bool?)
        case renewed(Overlay.Presentation.ID)
        case escape(Overlay.Presentation.ID?)
        case disarm(Overlay.Presentation.ID)
        case dismiss(Overlay.Presentation.ID, DismissReason, animated: Bool)
        case reply(Overlay.Presentation.ID)
        case dismissUnlessReplaced(Overlay.Presentation.ID)
        case answer(Overlay.Presentation.ID, DismissReason, closes: Bool)
        case withdraw(Overlay.Presentation.ID, animated: Bool)
        case dismissAll(Overlay.Reach, in: Overlay.Lane.ID?, animated: Bool)
        case configure(Overlay.Lane)
        case expand(Overlay.Lane.ID)
        case reserve(Overlay.Reservation)
        case release(Overlay.Reservation.ID)
        case wake
        case invalidate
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
        let readings = entries.lazy.compactMap { $0.presence?.budget?.running }
        let admissions = waiting.lazy.compactMap { request -> Duration? in
            let available = max(request.eligibleAt, request.replaces == nil ? refills[request.route]?.running ?? .zero : .zero)
            return available > time && admits(request.route) && isUnreserved(request) ? available : nil
        }
        return [readings.min(), admissions.min(), refills.values.lazy.compactMap(\.running).min()].compacted().min()
    }

    var heldBack: [Overlay.Lane.ID: Int] {
        let held = waiting.lazy.filter { $0.replaces == nil && $0.eligibleAt <= time && admits($0.route) && isUnreserved($0) && !hasVacancy(in: lane($0.overlay.lane), of: $0.parent) }
        return Dictionary(held.map { ($0.overlay.lane.id, 1) }, uniquingKeysWith: +)
    }

    func isBlocked(_ id: Overlay.Presentation.ID, by modal: Overlay.Presentation.ID?) -> Bool {
        modal.map { modal in id != modal && entries[id: id].map { descends($0.request, from: modal) } != true } ?? false
    }

    func modal(uncovering covered: Overlay.Presentation.ID?) -> Entry? { frontmost { $0.isLive && $0.overlay.interaction.isModal && $0.id != covered } }
    func configured(_ stated: Overlay.Lane) -> Overlay.Lane { lanes[stated.id] ?? stated }

    func lane(_ stated: Overlay.Lane) -> Overlay.Lane {
        var lane = configured(stated)
        lane.capacity = expanded.contains(lane.id) ? max(lane.capacity, lane.expandedCapacity ?? 0) : lane.capacity
        return lane
    }

    private func frontmost(where includes: (Entry) -> Bool) -> Entry? { host.isAttached ? entries.last { $0.request.isInWindow && includes($0) } : nil }

    private func descends(_ request: Request, from owner: Overlay.Presentation.ID) -> Bool {
        sequence(first: request) { $0.parent.flatMap { entries[id: $0]?.request } }.contains { $0.parent == owner }
    }

    private func admits(_ route: Route) -> Bool { host.promotes && route.parent.map { entries[id: $0]?.isLive == true } ?? true }
    private func isUnreserved(_ request: Request) -> Bool { !reservations.contains { $0.lane.id == request.overlay.lane.id && $0.priority > request.overlay.priority } }

    private func sharedPanel(for request: Request) -> Overlay.Presentation.ID? {
        switch (request.overlay.placement, configured(request.overlay.lane).panels) {
        case (.panel, .shared):
            entries.first { entry in
                entry.sharedPanel != nil && entry.request.route == request.route && entry.overlay.placement == request.overlay.placement
                    && entry.overlay.interaction.acceptsInput == request.overlay.interaction.acceptsInput
            }?.sharedPanel ?? request.id
        case (.window, _), (.inline, _), (.panel, .separate): nil
        }
    }

    private func group(of entry: Entry) -> Group {
        switch entry.overlay.placement {
        case .window(let point): .window(configured(entry.overlay.lane).band, point)
        case .inline: .inline(entry.overlay.lane.id)
        case .panel: .panel(entry.panel)
        }
    }

    private func exceedsItsCapacity(_ id: Overlay.Lane.ID) -> Bool {
        let shown = entries.filter { $0.isLive && $0.overlay.lane.id == id }
        return shown.first.map { shown.count > configured($0.overlay.lane).capacity } == true || waiting.contains { $0.overlay.lane.id == id && $0.eligibleAt <= time }
    }

    private func occupiedSlots(in lane: Overlay.Lane, of parent: Overlay.Presentation.ID?) -> Int {
        Set(entries.lazy.filter { $0.request.route == Route(lane: lane.id, parent: parent) && (lane.waitsForDeparture || $0.occupiesSlot) }.map(\.slot)).count
    }

    private func hasVacancy(in lane: Overlay.Lane, of parent: Overlay.Presentation.ID?) -> Bool { occupiedSlots(in: lane, of: parent) < lane.capacity }
    private func awaitsVacancy(in route: Route) -> Bool { waiting.contains { $0.route == route && $0.replaces == nil } }
    private func replaceable(_ id: Overlay.Presentation.ID) -> Entry? { entries[id: id].flatMap { $0.isLive ? $0 : nil } }

}

// --- [DISPATCH]

extension OverlaySchedule {
    mutating func receive(_ input: Input, at now: Duration) -> [Effect] {
        time = max(time, now)
        let (top, accepted) = (topInteractive?.id, acceptsInput)
        let effects = apply(input) + settle()
        let isReached = topInteractive?.id == top && accepted == acceptsInput
        let armed = top.flatMap { isReached ? nil : $0 }
        return effects + (armed.map { disarm($0) } ?? [])
    }

    private mutating func apply(_ input: Input) -> [Effect] {
        switch input {
        case .submit(let request): return submit(request)
        case .host(let next): return enter(next)
        case .presented(let id):
            let presented = entries[id: id].flatMap { $0.awaitsPresentation ? $0.request : nil }
            entries[id: id]?.presence?.isPresented = true
            return presented.map { [.publish(.presented(id, in: $0.overlay.lane))] } ?? []
        case .removed(let id): return remove(id)
        case .terminated(let ids, let reason): return ids.flatMap { withdraw($0, reason: reason, animated: false) + remove($0) }
        case .exposed(let id, let exposure):
            entries[id: id]?.panelExposure = exposure
            return []
        case .hovered(let id, let isHovered):
            entries[id: id]?.presence?.isHovered = isHovered
            return []
        case .unfolded(let id, let isOpen):
            switch entries[id: id].map(group(of:)) {
            case let group? where isOpen: unfolded.insert(group)
            case let group?: unfolded.remove(group)
            case nil: break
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
            let fullTime = entries[id: id]?.request.fullTime ?? waiting[id: id]?.fullTime
            entries[id: id]?.request.overlay.timeout = fullTime
            entries[id: id]?.presence?.budget = fullTime.map(Budget.paused)
            waiting[id: id]?.overlay.timeout = fullTime
            return []
        case .escape(let id): return escape(id ?? topInteractive?.id)
        case .disarm(let id): return disarm(id)
        case .dismiss(let id, let reason, let animated): return dismiss(id, reason: reason, animated: animated)
        case .reply(let id): return dismiss(id, reason: .programmatic)
        case .dismissUnlessReplaced(let id): return waiting.contains { $0.replaces == id } ? [] : dismiss(id, reason: .programmatic)
        case .answer(let id, let reason, let closes): return entries[id: id]?.presence?.closing == reason ? answer(id, reason: reason, closes: closes) : []
        case .withdraw(let id, let animated): return withdraw(id, reason: .dismissed(.programmatic), animated: animated)
        case .dismissAll(let reach, let lane, let animated): return dismissAll(reach, in: lane, animated: animated)
        case .configure(let lane):
            lanes[lane.id] = lane
            entries.sort { [lanes] first, second in first.rank(in: lanes) < second.rank(in: lanes) }
            return []
        case .expand(let lane):
            expanded.insert(lane)
            return []
        case .reserve(let reservation): return isInvalidated ? [] : reserve(reservation)
        case .release(let id): return reservations.remove(id: id).map { [.publish(.released($0))] } ?? []
        case .wake: return entries.filter { $0.presence?.budget?.running.map { $0 <= time } == true }.flatMap { depart($0.id, by: .init(reason: .timedOut, animated: true)) }
        case .invalidate where !isInvalidated: return invalidate() + [.publish(.invalidated)]
        case .invalidate: return []
        }
    }

    private mutating func enter(_ next: Host) -> [Effect] {
        let previous = exchange(&host, with: isInvalidated ? Host() : next)
        switch (previous.isAttached, host.isAttached) {
        case (false, true): return [.publish(.attached)]
        case (true, false):
            unfolded.removeAll()
            entries.ids.forEach { id in
                entries[id: id]?.panelExposure = nil
                entries[id: id]?.presence?.isEscapeArmed = false
                entries[id: id]?.request.holdTimeout(true)
            }
            return [.publish(.detached)]
        case (true, true), (false, false): return []
        }
    }

    private mutating func reserve(_ reservation: Overlay.Reservation) -> [Effect] {
        reservations.updateOrAppend(reservation)
        let outranked = entries.filter { $0.overlay.lane.id == reservation.lane.id && $0.overlay.priority < reservation.priority }
        return outranked.flatMap { depart($0.id, by: .init(reason: .replaced, animated: true)) } + [.publish(.reserved(reservation))]
    }
}

// --- [DISMISSAL]

extension OverlaySchedule {
    private mutating func dismissAll(_ reach: Overlay.Reach, in lane: Overlay.Lane.ID?, animated: Bool) -> [Effect] {
        let includes = { (request: Request) in lane.map { $0 == request.overlay.lane.id } ?? true }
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
        case let entry? where entry.presence?.closing != nil && reason != .closed: return []
        case let entry? where entry.isLive && entry.overlay.shouldClose != nil && reason != .closed:
            entries[id: id]?.presence?.closing = reason
            entries[id: id]?.presence?.closesAnimated = animated
            return [.confirmClose(id, reason)]
        default: return withdraw(id, reason: .dismissed(reason), animated: animated)
        }
    }

    private mutating func answer(_ id: Overlay.Presentation.ID, reason: DismissReason, closes: Bool) -> [Effect] {
        let animated = entries[id: id]?.presence?.closesAnimated == true
        entries[id: id]?.presence?.closing = nil
        entries[id: id]?.presence?.isEscapeArmed = false
        return [.publish(.answered(id, reason, closes: closes))] + (closes ? depart(id, by: .init(reason: .dismissed(reason), animated: animated)) : [])
    }

    private mutating func escape(_ id: Overlay.Presentation.ID?) -> [Effect] {
        switch id.flatMap({ entries[id: $0] }) {
        case let entry? where !entry.isReachable || !entry.overlay.allowsInteractiveDismissal || entry.presence?.closing != nil: return []
        case let entry? where entry.overlay.requiresTwoStageEscape && !entry.isEscapeArmed:
            entries.filter(\.isEscapeArmed).ids.forEach { entries[id: $0]?.presence?.isEscapeArmed = false }
            entries[id: entry.id]?.presence?.isEscapeArmed = true
            return [.announceEscape]
        case let entry?: return dismiss(entry.id, reason: .escape)
        case nil: return []
        }
    }

    private mutating func disarm(_ id: Overlay.Presentation.ID) -> [Effect] {
        entries[id: id]?.presence?.isEscapeArmed = false
        return []
    }
}

// --- [SUBMISSION]

extension OverlaySchedule {
    private mutating func submit(_ request: Request) -> [Effect] {
        let isOrphaned = request.parent.map { entries[id: $0]?.isLive != true } == true
        return switch (isInvalidated, isOrphaned) {
        case (true, _): [finished(request, .invalidated)]
        case (false, true): [finished(request, .ownerReleased)]
        case (false, false): enqueue(request)
        }
    }

    private mutating func enqueue(_ request: Request) -> [Effect] {
        let (peers, debounce) = (waiting.filter { $0.route == request.route }, request.overlay.debounce)
        let queued = request.replaces.flatMap { peers[id: $0] }
        let shown = request.replaces.flatMap(replaceable).flatMap { $0.request.route == request.route ? $0 : nil }
        let rival = shown.flatMap { shown in peers.first { $0.replaces == shown.id } }
        let debounced = debounce.flatMap { debounce in shown == nil ? peers.first { $0.overlay.debounce.map(\.key) == debounce.key && $0.replaces == nil } : nil }
        let displaced = queued ?? rival ?? debounced
        switch (request.replaces, queued, shown) {
        case (.some, nil, nil) where request.overlay.requiresReplaced: return [finished(request, .replacementUnavailable)]
        default:
            var admitted = request
            admitted.replaces = queued?.replaces ?? shown?.id
            admitted.position = displaced?.position ?? shown?.request.position ?? nextPosition
            admitted.eligibleAt = debounce.map { time + max($0.interval, request.overlay.delay) } ?? displaced?.eligibleAt ?? time + request.overlay.delay
            nextPosition += displaced == nil && shown == nil ? 1 : 0
            let replaced = displaced.map { withdraw($0.id, reason: .replaced) } ?? []
            waiting.insert(admitted, at: waiting.partitioningIndex { $0.position > admitted.position })
            return replaced + overflow(of: admitted)
        }
    }

    private mutating func overflow(of request: Request) -> [Effect] {
        let lane = lane(request.overlay.lane)
        let (order, limit, reason): (Overlay.Lane.Order, Int, Overlay.EndReason) =
            lane.arrival == .replacesOldest ? (.lifo, min(max(1, lane.capacity), lane.waitingLimit), .replaced) : (lane.order, lane.waitingLimit, .overflowed)
        let peers = waiting.filter { $0.route == request.route && $0.replaces == nil }.sorted { first, second in first.precedes(second, in: order) }
        return peers.dropFirst(max(0, limit)).flatMap { withdraw($0.id, reason: reason) }
    }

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

    private func finished(_ request: Request, _ reason: Overlay.EndReason) -> Effect { .publish(.finished(request.id, in: request.overlay.lane, reason)) }
}

// --- [DEPARTURES]

extension OverlaySchedule {
    private var requests: [Request] { Array(chain(waiting, entries.reversed().map(\.request))) }

    private mutating func depart(_ id: Overlay.Presentation.ID, by departure: Entry.Departure) -> [Effect] {
        switch entries[id: id] {
        case let entry? where entry.isLive:
            let orphaned = retire(requests.filter { descends($0, from: id) }, .ownerReleased)
            let abandoned = abandonReplacement(of: entry)
            releaseSlot(of: entry.request, isRefilled: departure.isRefilled) { $0.entries[id: id]?.stage = .leaving(departure) }
            entries[id: id]?.request.overlay.timeout = entry.presence?.budget?.remaining(at: time)
            return orphaned + abandoned
        default: return []
        }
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
        let entry = entries[id: id]
        switch (entry?.request, entry?.stage) {
        case (var request?, .leaving(let departure)):
            releaseSlot(of: request, isRefilled: departure.isRefilled) { $0.entries.remove(id: id) }
            switch departure.reason {
            case let reason?: return [finished(request, reason)]
            case nil:
                request.replaces = nil
                waiting.insert(request, at: waiting.partitioningIndex { $0.position > request.position })
                return overflow(of: request)
            }
        default: return []
        }
    }

    private mutating func releaseSlot(of request: Request, isRefilled: Bool, _ release: (inout Self) -> Void) {
        let (route, lane) = (request.route, lane(request.overlay.lane))
        let occupied = occupiedSlots(in: lane, of: request.parent)
        release(&self)
        let opens = occupied >= lane.capacity && occupiedSlots(in: lane, of: request.parent) < occupied
        refills[route] = refills[route] ?? (opens && !isRefilled && lane.refillDelay > .zero && awaitsVacancy(in: route) ? Budget.paused(lane.refillDelay).switched(on: admits(route), at: time) : nil)
    }

    private mutating func invalidate() -> [Effect] {
        (host, isInvalidated) = (Host(), true)
        reservations.removeAll()
        return retire(requests, .invalidated)
    }

    private mutating func retire(_ requests: [Request], _ reason: Overlay.EndReason) -> [Effect] {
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
        let stranded = entries.filter { !$0.isLive && (!host.isAttached || ($0.request.isInWindow && !host.exposure.isVisible)) }.ids.flatMap { remove($0) }
        expanded = expanded.filter { exceedsItsCapacity($0) }
        refills = refills.filter { route, budget in awaitsVacancy(in: route) && budget.remaining(at: time) > .zero }
        refills.keys.forEach { refills[$0] = refills[$0]?.switched(on: admits($0), at: time) }
        let ready = waiting.filter { admits($0.route) && $0.eligibleAt <= time && isUnreserved($0) }
        let routes = OrderedDictionary(grouping: ready, by: \.route).values.compactMap { peers in
            peers.first.map { leader in
                let order = configured(leader.overlay.lane).order
                return peers.sorted { first, second in first.precedes(second, in: order) }
            }
        }
        let promoted = routes.joined().flatMap { request in waiting[id: request.id].map { admit($0) } ?? [] }
        return stranded + promoted + read()
    }

    private mutating func admit(_ request: Request) -> [Effect] {
        let (route, lane) = (request.route, lane(request.overlay.lane))
        let isRefilling = refills[route] != nil
        let hasVacancy = hasVacancy(in: lane, of: request.parent)
        switch (request.replaces.map(replaceable), hasVacancy, isRefilling || hasVacancy ? nil : displaced(by: request, in: lane)) {
        case (.some(let target?), _, _):
            present(request, in: target.slot)
            return depart(target.id, by: .init(reason: .replaced, animated: request.animated, handoff: request.overlay.handoff))
        case (.some(nil), _, _): return withdraw(request.id, reason: .replacementUnavailable)
        case (nil, true, _) where !isRefilling:
            present(request, in: Tagged())
            refills[route] = lane.refillDelay > .zero && awaitsVacancy(in: route) && self.hasVacancy(in: lane, of: request.parent) ? .running(until: time + lane.refillDelay) : nil
            return []
        case (nil, _, let displaced?):
            let departed = depart(displaced.id, by: .init(reason: lane.arrival == .postponesWeaker ? nil : .replaced, animated: request.animated))
            present(request, in: displaced.slot)
            return departed
        case (nil, _, nil): return []
        }
    }

    private func displaced(by request: Request, in lane: Overlay.Lane) -> Entry? {
        let shown = entries.filter { $0.request.route == request.route && $0.isLive }
        return switch lane.arrival {
        case _ where occupiedSlots(in: lane, of: request.parent) > lane.capacity: nil
        case .waits: nil
        case .replacesWeaker, .postponesWeaker:
            shown.max { first, second in first.request.precedes(second.request, in: .priority) }.flatMap { $0.overlay.priority < request.overlay.priority ? $0 : nil }
        case .replacesOldest: shown.filter { $0.overlay.priority <= request.overlay.priority }.min { first, second in first.request.position < second.request.position }
        }
    }

    private mutating func present(_ request: Request, in slot: Tagged<Slot, UUID>) {
        var admitted = request
        admitted.holdTimeout(true)
        waiting.remove(id: request.id)
        let entry = Entry(admitted, slot: slot, sharedPanel: sharedPanel(for: request))
        let rank = entry.rank(in: lanes)
        let index = entries.partitioningIndex { $0.rank(in: lanes) > rank }
        entries.insert(entry, at: index)
    }

    private mutating func read() -> [Effect] {
        let modal = modal?.id
        let groups = OrderedDictionary(grouping: entries.lazy.filter(\.isLive), by: group(of:))
        unfolded.formIntersection(groups.keys)
        return groups.elements.flatMap { group, cards in
            let front = cards.last { !isBlocked($0.id, by: modal) }
            let folded = !unfolded.contains(group) && front.map { configured($0.overlay.lane).arrangement.deck != nil } == true
            let held = cards.contains { card in
                card.request.isReadingHeld
                    || (card.presence?.isHovered == true && (!folded || card.id == front?.id) && !isBlocked(card.id, by: modal) && (card.panelExposure ?? host.exposure).acceptsInput)
            }
            return cards.compactMap { entry -> Effect? in
                let covered = folded && entry.id != front?.id
                let exposure: Exposure = !host.isAttached || covered || isBlocked(entry.id, by: modal) ? .hidden : entry.panelExposure ?? host.exposure
                let readable = exposure.isReadable && (exposure.acceptsInput || !entry.overlay.interaction.acceptsInput) && !host.isSuspended && entry.phase == .presented
                let spendsTime = readable && !held && entry.request.holdsAutomaticTimeout != true
                var presence = entry.presence
                presence?.isCovered = covered
                presence?.exposure = exposure
                presence?.isHovered = exposure.acceptsInput && entry.presence?.isHovered == true
                presence?.isEscapeArmed = exposure.acceptsInput && entry.isEscapeArmed
                presence?.budget = entry.presence?.budget?.switched(on: spendsTime, at: time)
                entries[id: entry.id]?.presence = presence
                entries[id: entry.id]?.request.awaitsAnnouncement = !readable && entry.request.awaitsAnnouncement
                return readable && entry.request.awaitsAnnouncement ? .announce(entry.id) : nil
            }
        }
    }
}
