internal import Algorithms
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
        var acceptsInput: Bool { state.acceptsInput }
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

        init(id: Overlay.Presentation.ID = Overlay.Presentation.ID(), _ overlay: Overlay, replaces: Overlay.Presentation.ID? = nil, parent: Overlay.Presentation.ID? = nil, animated: Bool = true) {
            (self.id, self.overlay, self.replaces, self.parent, self.animated) = (id, overlay, replaces, parent, animated)
            fullTime = overlay.timeout
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

        var isInWindow: Bool { overlay.placement.isInWindow }
        fileprivate var route: Route { Route(lane: overlay.lane.id, parent: parent) }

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

    fileprivate enum Budget: Equatable {
        case paused(Duration)
        case running(until: Duration)

        var deadline: Duration? {
            switch self {
            case .running(let deadline): deadline
            case .paused: nil
            }
        }

        func remaining(at now: Duration) -> Duration {
            switch self {
            case .paused(let duration): duration
            case .running(let deadline): max(.zero, deadline - now)
            }
        }

        func running(_ runs: Bool, at now: Duration) -> Self {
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
            var isReadingHeld = false
            var isEscapeArmed = false
            var closing: DismissReason?
            var closesAnimated = true
            var budget: Budget?
            var announcement: AttributedString?
        }

        fileprivate struct Departure: Equatable {
            let reason: Overlay.EndReason?
            let animated: Bool
            var handoff: Overlay.Handoff?

            var holdsSlot: Bool { handoff != nil }
            var isRefilled: Bool { !holdsSlot && (reason == nil || reason == .replaced) }
        }

        fileprivate enum Stage: Equatable {
            case live(Presence)
            case leaving(Departure)
        }

        fileprivate(set) var request: Request
        let slot: Tagged<Slot, UUID>
        fileprivate var stage: Stage
        fileprivate var exposure: Exposure?

        fileprivate init(_ request: Request, slot: Tagged<Slot, UUID>) {
            (self.request, self.slot) = (request, slot)
            stage = .live(Presence(budget: request.overlay.timeout.map(Budget.paused), announcement: request.overlay.announcement))
        }

        var id: Overlay.Presentation.ID { request.id }
        var overlay: Overlay { request.overlay }
        var isLive: Bool { presence != nil }
        var isAnimated: Bool { handoff != .cut && (departure?.animated ?? request.animated) }

        var handoff: Overlay.Handoff? {
            switch stage {
            case .live: request.replaces.map { _ in overlay.handoff }
            case .leaving(let departure): departure.handoff
            }
        }

        var isEscapeArmed: Bool { presence?.isEscapeArmed == true }

        var phase: Overlay.Phase {
            switch stage {
            case .live(let presence): presence.closing.map(Overlay.Phase.confirmingClose) ?? (presence.isPresented ? .presented : .presenting)
            case .leaving(let departure): departure.reason.map(Overlay.Phase.dismissing) ?? .queued
            }
        }

        fileprivate var presence: Presence? {
            get {
                switch stage {
                case .live(let presence): presence
                case .leaving: nil
                }
            }
            set { stage = newValue.map(Stage.live) ?? stage }
        }

        fileprivate var departure: Departure? {
            switch stage {
            case .live: nil
            case .leaving(let departure): departure
            }
        }

        fileprivate var occupiesSlot: Bool { departure?.holdsSlot ?? true }
    }

    fileprivate enum Group: Hashable {
        case window(Overlay.Band, UnitPoint)
        case lane(Overlay.Lane.ID)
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
        case exposed(Overlay.Presentation.ID, Exposure)
        case hovered(Overlay.Presentation.ID, Bool)
        case readingHeld(Overlay.Presentation.ID, Bool)
        case renewed(Overlay.Presentation.ID)
        case escape(Overlay.Presentation.ID?)
        case disarm(Overlay.Presentation.ID)
        case dismiss(Overlay.Presentation.ID, DismissReason, animated: Bool)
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
        case announce(AttributedString)
        case announceEscape
        case publish(Overlay.Event)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

extension OverlaySchedule {
    var acceptsInput: Bool { host.exposure.acceptsInput }
    var modal: Entry? { frontmost { $0.isLive && $0.overlay.interaction.isModal } }
    var backdropOwner: Entry? { modal ?? frontmost { $0.isLive && $0.overlay.interaction.backdrop != nil } ?? frontmost { $0.overlay.interaction.backdrop != nil } }
    var topInteractive: Entry? {
        let modal = modal?.id
        return frontmost { $0.isLive && $0.overlay.interaction.acceptsInput && !isBlocked($0.id, by: modal) }
    }

    var ordered: [Entry] {
        let depth: (Int, Entry) -> (Overlay.Band, UInt64, Int) = { offset, entry in (lane(entry.overlay.lane).band, entry.request.position, offset) }
        return entries.enumerated().sorted { first, second in depth(first.offset, first.element) < depth(second.offset, second.element) }.map(\.element)
    }

    var deadline: Duration? {
        let readings = entries.lazy.compactMap { $0.presence?.budget?.deadline }
        let admissions = waiting.compactMap { request -> Duration? in
            let available = max(request.eligibleAt, request.replaces == nil ? refills[request.route]?.deadline ?? .zero : .zero)
            return available > time && admits(request.route) && isUnreserved(request) ? available : nil
        }
        return [readings.min(), admissions.min(), refills.values.lazy.compactMap(\.deadline).min()].compacted().min()
    }

    var heldBack: [Overlay.Lane.ID: Int] {
        let ready = waiting.filter { $0.replaces == nil && $0.eligibleAt <= time && admits($0.route) && isUnreserved($0) }
        return Dictionary(grouping: ready.filter { !hasVacancy(in: lane($0.overlay.lane), of: $0.parent) }, by: \.overlay.lane.id).mapValues(\.count)
    }

    func phase(of id: Overlay.Presentation.ID) -> Overlay.Phase? { entries[id: id]?.phase ?? waiting[id: id].map { _ in .queued } }

    func isBlocked(_ id: Overlay.Presentation.ID, by modal: Overlay.Presentation.ID?) -> Bool {
        modal.map { modal in id != modal && entries[id: id].map { descends($0.request, from: modal) } != true } ?? false
    }

    private func frontmost(where includes: (Entry) -> Bool) -> Entry? { ordered.last { host.isAttached && $0.request.isInWindow && includes($0) } }

    private func descends(_ request: Request, from owner: Overlay.Presentation.ID) -> Bool {
        sequence(first: request) { $0.parent.flatMap { entries[id: $0]?.request } }.contains { $0.parent == owner }
    }

    private func admits(_ route: Route) -> Bool { host.promotes && route.parent.map { entries[id: $0]?.isLive == true } ?? true }

    private func isUnreserved(_ request: Request) -> Bool { !reservations.contains { $0.lane.id == request.overlay.lane.id && $0.priority > request.overlay.priority } }

    func configured(_ stated: Overlay.Lane) -> Overlay.Lane { lanes[stated.id] ?? stated }

    func lane(_ stated: Overlay.Lane) -> Overlay.Lane {
        var lane = configured(stated)
        lane.capacity = expanded.contains(lane.id) ? max(lane.capacity, lane.expandedCapacity ?? 0) : lane.capacity
        return lane
    }

    func sharesPanel(_ entry: Entry) -> Bool { !entry.request.isInWindow && lane(entry.overlay.lane).panels == .shared }

    private func group(of entry: Entry) -> Group {
        switch entry.overlay.placement {
        case .window(let point): .window(entry.overlay.lane.band, point)
        case .inline: .lane(entry.overlay.lane.id)
        case .panel: sharesPanel(entry) ? .lane(entry.overlay.lane.id) : .panel(entry.id)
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

    private func exposure(of entry: Entry, blockedBy modal: Overlay.Presentation.ID?) -> Exposure {
        let isCovered = !host.isAttached || (entry.request.isInWindow && isBlocked(entry.id, by: modal))
        return isCovered ? .hidden : entry.exposure ?? host.exposure
    }

    private func isReachable(_ entry: Entry) -> Bool { entry.isLive && entry.overlay.interaction.acceptsInput && exposure(of: entry, blockedBy: modal?.id).acceptsInput }
}

// --- [TRANSITIONS]

extension OverlaySchedule {
    mutating func receive(_ input: Input, at now: Duration) -> [Effect] {
        time = max(time, now)
        let (top, accepted) = (topInteractive?.id, acceptsInput)
        let effects = apply(input) + settle()
        switch top {
        case let id? where topInteractive?.id != id || (accepted && !acceptsInput): entries[id: id]?.presence?.isEscapeArmed = false
        default: break
        }
        return effects
    }

    private mutating func apply(_ input: Input) -> [Effect] {
        switch input {
        case .submit(let request): return submit(request)
        case .host(let next): return enter(next)
        case .presented(let id):
            let presented = entries[id: id].flatMap { $0.presence?.isPresented == false ? $0.request : nil }
            entries[id: id]?.presence?.isPresented = true
            return presented.map { [.publish(.presented(id, in: $0.overlay.lane))] } ?? []
        case .removed(let id): return remove(id)
        case .exposed(let id, let exposure):
            entries[id: id]?.exposure = exposure
            return exposure.acceptsInput ? [] : disarm(id)
        case .hovered(let id, let isHovered):
            entries[id: id]?.presence?.isHovered = isHovered
            return []
        case .readingHeld(let id, let isHeld):
            entries[id: id]?.presence?.isReadingHeld = isHeld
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
        case .dismissUnlessReplaced(let id): return waiting.contains { $0.replaces == id } ? [] : dismiss(id, reason: .programmatic)
        case .answer(let id, let reason, let closes): return entries[id: id]?.presence?.closing == reason ? answer(id, reason: reason, closes: closes) : []
        case .withdraw(let id, let animated): return withdraw(id, reason: .dismissed(.programmatic)) + depart(id, by: .init(reason: .dismissed(.programmatic), animated: animated))
        case .dismissAll(let reach, let lane, let animated): return dismissAll(reach, in: lane, animated: animated)
        case .configure(let lane):
            lanes[lane.id] = lane
            return []
        case .expand(let lane):
            expanded.insert(lane)
            return []
        case .reserve(let reservation): return isInvalidated ? [] : reserve(reservation)
        case .release(let id): return reservations.remove(id: id).map { [.publish(.released($0))] } ?? []
        case .wake: return entries.filter { $0.presence?.budget?.deadline.map { $0 <= time } == true }.flatMap { depart($0.id, by: .init(reason: .timedOut, animated: true)) }
        case .invalidate where !isInvalidated: return invalidate() + [.publish(.invalidated)]
        case .invalidate: return []
        }
    }

    // --- [HOST]

    private mutating func enter(_ next: Host) -> [Effect] {
        let previous = host
        host = isInvalidated ? Host() : next
        switch (previous.isAttached, host.isAttached) {
        case (false, true): return [.publish(.attached)]
        case (true, false):
            entries.ids.forEach { id in
                entries[id: id]?.exposure = nil
                entries[id: id]?.presence?.isEscapeArmed = false
            }
            return [.publish(.detached)]
        case (true, true), (false, false): return []
        }
    }

    private mutating func reserve(_ reservation: Overlay.Reservation) -> [Effect] {
        reservations.updateOrAppend(reservation)
        let outranked = ordered.filter { $0.overlay.lane.id == reservation.lane.id && $0.overlay.priority < reservation.priority }
        return outranked.flatMap { depart($0.id, by: .init(reason: .replaced, animated: true)) } + [.publish(.reserved(reservation))]
    }

    // --- [DISMISSAL]

    private mutating func dismissAll(_ reach: Overlay.Reach, in lane: Overlay.Lane.ID?, animated: Bool) -> [Effect] {
        let includes = { (request: Request) in lane.map { $0 == request.overlay.lane.id } ?? true }
        switch reach {
        case .frontmost: return ordered.last { $0.isLive && includes($0.request) }.map { dismiss($0.id, reason: .programmatic, animated: animated) } ?? []
        case .presented, .everything:
            let withdrawn = reach == .everything ? waiting.filter(includes).ids.flatMap { withdraw($0, reason: .dismissed(.programmatic)) } : []
            return withdrawn + entries.filter { includes($0.request) }.flatMap { depart($0.id, by: .init(reason: .dismissed(.programmatic), animated: animated)) }
        }
    }

    private mutating func dismiss(_ id: Overlay.Presentation.ID, reason: DismissReason, animated: Bool = true) -> [Effect] {
        switch entries[id: id] {
        case let entry? where !entry.isLive || (reason.isInteractive && !(entry.overlay.allowsInteractiveDismissal && (isReachable(entry) || !entry.request.isInWindow))): return []
        case let entry? where entry.overlay.shouldClose == nil || reason == .closed: return depart(id, by: .init(reason: .dismissed(reason), animated: animated))
        case let entry?:
            entries[id: id]?.presence?.closing = entry.presence?.closing ?? reason
            entries[id: id]?.presence?.closesAnimated = animated
            return entry.presence?.closing == nil ? [.confirmClose(id, reason)] : []
        case nil: return withdraw(id, reason: .dismissed(reason))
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
        case let entry? where !isReachable(entry) || !entry.overlay.allowsInteractiveDismissal || entry.presence?.closing != nil: return []
        case let entry? where entry.overlay.requiresTwoStageEscape && !entry.isEscapeArmed:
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

    // --- [SUBMISSION]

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
            waiting.append(admitted)
            return replaced + overflow(of: admitted)
        }
    }

    private mutating func overflow(of request: Request) -> [Effect] {
        let lane = lane(request.overlay.lane)
        let order = lane.arrival == .replacesOldest ? .lifo : lane.order
        let peers = waiting.filter { $0.route == request.route && $0.replaces == nil }.sorted { first, second in first.precedes(second, in: order) }
        let limit = max(0, lane.arrival == .replacesOldest ? min(max(1, lane.capacity), lane.waitingLimit) : lane.waitingLimit)
        return peers.dropFirst(limit).flatMap { withdraw($0.id, reason: lane.arrival == .replacesOldest ? .replaced : .overflowed) }
    }

    private mutating func withdraw(_ id: Overlay.Presentation.ID, reason: Overlay.EndReason) -> [Effect] { waiting.remove(id: id).map { [finished($0, reason)] } ?? [] }

    private func finished(_ request: Request, _ reason: Overlay.EndReason) -> Effect { .publish(.finished(request.id, in: request.overlay.lane, reason)) }

    // --- [DEPARTURES]

    private mutating func depart(_ id: Overlay.Presentation.ID, by departure: Entry.Departure) -> [Effect] {
        switch entries[id: id] {
        case let entry? where entry.isLive:
            let orphaned = retire(requests.filter { descends($0, from: id) }, .ownerReleased)
            let abandoned = abandonReplacement(of: entry)
            releaseSlot(of: entry.request, isRefilled: departure.isRefilled) { $0.entries[id: id]?.stage = .leaving(departure) }
            entries[id: id]?.request.overlay.timeout = entry.presence?.budget?.remaining(at: time)
            entries[id: id]?.request.overlay.announcement = entry.presence?.announcement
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
        switch (entries[id: id], entries[id: id]?.departure) {
        case (let entry?, let departure?):
            releaseSlot(of: entry.request, isRefilled: departure.isRefilled) { $0.entries.remove(id: id) }
            var postponed = entry.request
            postponed.replaces = nil
            switch departure.reason {
            case let reason?: return [finished(entry.request, reason)]
            case nil:
                waiting.append(postponed)
                return overflow(of: postponed)
            }
        default: return []
        }
    }

    private mutating func releaseSlot(of request: Request, isRefilled: Bool, _ release: (inout Self) -> Void) {
        let (route, lane) = (request.route, lane(request.overlay.lane))
        let occupied = occupiedSlots(in: lane, of: request.parent)
        release(&self)
        let opens = occupied >= lane.capacity && occupiedSlots(in: lane, of: request.parent) < occupied
        refills[route] = refills[route] ?? (opens && !isRefilled && lane.refillDelay > .zero && awaitsVacancy(in: route) ? Budget.paused(lane.refillDelay).running(admits(route), at: time) : nil)
    }

    private var requests: [Request] { Array(chain(waiting, ordered.reversed().map(\.request))) }

    private mutating func invalidate() -> [Effect] {
        (host, isInvalidated) = (Host(), true)
        reservations.removeAll()
        return retire(requests, .invalidated)
    }

    private mutating func retire(_ requests: [Request], _ reason: Overlay.EndReason) -> [Effect] {
        requests.map { request in
            waiting.remove(id: request.id)
            let departure = entries.remove(id: request.id)?.departure
            return finished(request, departure?.reason ?? reason)
        }
    }

    // --- [SETTLING]

    private mutating func settle() -> [Effect] {
        let stranded = entries.filter { !$0.isLive && !($0.request.isInWindow ? host.isAttached && host.exposure.isVisible : host.isAttached) }.ids.flatMap { remove($0) }
        expanded = expanded.filter { exceedsItsCapacity($0) }
        refills = refills.filter { route, budget in awaitsVacancy(in: route) && budget.remaining(at: time) > .zero }
        refills.keys.forEach { refills[$0] = refills[$0]?.running(admits($0), at: time) }
        let ready = waiting.filter { admits($0.route) && $0.eligibleAt <= time && isUnreserved($0) }
        let routes = OrderedDictionary(grouping: ready.sorted { first, second in first.position < second.position }, by: \.route).values.map { peers in
            peers.sorted { first, second in first.precedes(second, in: lane(second.overlay.lane).order) }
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
        case _ where shown.count > lane.capacity: nil
        case .waits: nil
        case .replacesWeaker, .postponesWeaker:
            shown.max { first, second in first.request.precedes(second.request, in: .priority) }.flatMap { $0.overlay.priority < request.overlay.priority ? $0 : nil }
        case .replacesOldest: shown.filter { $0.overlay.priority <= request.overlay.priority }.min { first, second in first.request.position < second.request.position }
        }
    }

    private mutating func present(_ request: Request, in slot: Tagged<Slot, UUID>) {
        waiting.remove(id: request.id)
        entries.append(Entry(request, slot: slot))
    }

    private mutating func read() -> [Effect] {
        let modal = modal?.id
        let live = entries.filter(\.isLive).map { ($0, exposure(of: $0, blockedBy: modal)) }
        live.forEach { entry, exposure in entries[id: entry.id]?.presence?.isHovered = entry.presence?.isHovered == true && exposure.acceptsInput }
        let held = Set(entries.lazy.filter { $0.presence?.isHovered == true || $0.presence?.isReadingHeld == true }.map { group(of: $0) })
        let decks = Dictionary(grouping: ordered.filter { $0.isLive && lane($0.overlay.lane).arrangement.deck != nil }) { group(of: $0) }
        let covered = Set(decks.values.lazy.flatMap { $0.dropLast() }.map(\.id))
        return live.flatMap { entry, exposure -> [Effect] in
            let isReadable = exposure.isReadable && (exposure.acceptsInput || !entry.overlay.interaction.acceptsInput) && !host.isSuspended && entry.phase == .presented
            entries[id: entry.id]?.presence?.budget = entry.presence?.budget?.running(isReadable && !held.contains(group(of: entry)) && !covered.contains(entry.id), at: time)
            let announcement = isReadable ? entries[id: entry.id]?.presence?.announcement.take() : nil
            return announcement.map { [.announce($0)] } ?? []
        }
    }
}
