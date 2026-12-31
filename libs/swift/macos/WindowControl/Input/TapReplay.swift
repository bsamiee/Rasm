internal import CoreGraphics
internal import DequeModule
internal import Desktop
internal import Foundation
internal import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

struct TapReplay: Sendable {
    struct Packet: Sendable {
        let sequence: UUID
        let origin: InstalledTap?
        let data: Data
    }

    private enum Decision: Sendable {
        case held
        case raising(EventTapRouter.Raise)
        case resolved(submits: Bool)

        var request: EventTapRouter.Raise? {
            switch self {
            case .raising(let request): request
            case .held, .resolved: nil
            }
        }

        var isResolved: Bool {
            switch self {
            case .resolved: true
            case .held, .raising: false
            }
        }

        var submits: Bool {
            switch self {
            case .resolved(let submits): submits
            case .held, .raising: true
            }
        }
    }

    var origin: InstalledTap?
    var raises: [EventTapRouter.Raise] = []
    var missingCopies = 0
    private var packets = Deque<Packet>()
    private var decisions: [UUID: Decision] = [:]
    private var clicks: [MouseButton: UUID] = [:]
    private var wheel: WheelCapture<EventTapRouter.Raise>?

    var buttons: Set<MouseButton> { Set(clicks.keys) }

    var deadline: Duration? { decisions.values.lazy.compactMap(\.request?.deadline).min() }

    func isPending(_ request: EventTapRouter.Raise, at now: Duration) -> Bool {
        decisions[request.id]?.request == request && request.deadline.map { deadline in now < deadline } != false
    }

    func isRaising(_ id: UUID) -> Bool { decisions[id]?.request != nil }

    // --- [RECEIPTS]

    mutating func hold(_ copy: Data) -> UUID {
        let id = UUID()
        decisions[id] = .held
        append(copy, to: id)
        return id
    }

    mutating func append(_ data: Data?, to id: UUID) { packets.append(contentsOf: data.map { data in [Packet(sequence: id, origin: origin, data: data)] } ?? []) }

    mutating func decide(_ id: UUID?, submits: Bool = true) {
        let pending = id.flatMap { id in decisions[id].map { decision in decision.isResolved ? [:] : [id: Decision.resolved(submits: submits)] } }
        decisions.merge(pending ?? [:]) { _, next in next }
    }

    mutating func expire(at now: Duration) { withdraw { request in request.deadline.map { deadline in deadline <= now } == true } }

    mutating func withdraw(where isStale: (EventTapRouter.Raise) -> Bool = { _ in true }) {
        decisions = decisions.mapValues { decision in decision.request.map(isStale) == true ? .resolved(submits: true) : decision }
    }

    mutating func takeReady() -> [Packet] {
        let ready = packets.prefix { packet in decisions[packet.sequence]?.isResolved != false }
        let submitted = ready.filter { packet in decisions[packet.sequence]?.submits != false }
        packets.removeFirst(ready.count)
        let live = Set(packets.map(\.sequence)).union(clicks.values)
        decisions = decisions.filter { id, decision in live.contains(id) || !decision.isResolved }
        return Array(submitted)
    }

    // --- [CLICKS]

    mutating func replay(_ press: Data?, for button: MouseButton, releasedBy sample: TapEventSample?) {
        let isRelease = sample?.buttonChange == .button(button, .up)
        let copies = isRelease ? press.flatMap { down in sample?.data.map { up in [down, up] } } : press.map { down in [down] }
        let id = UUID()
        (copies ?? []).forEach { copy in append(copy, to: id) }
        missingCopies += press != nil && copies == nil ? 1 : 0
    }

    mutating func follow(_ sample: TapEventSample, copying: () -> Data?) -> Bool {
        switch sample.buttonChange {
        case .button(let button, let phase) where clicks[button] != nil:
            let id = phase == .down ? nil : clicks[button]
            let copy = id.flatMap { _ in copying() }
            missingCopies += id != nil && copy == nil ? 1 : 0
            decide(copy == nil ? clicks[button] : nil)
            clicks[button] = copy == nil || phase == .up ? nil : id
            append(copy, to: id ?? UUID())
            return copy != nil
        default: return false
        }
    }

    // --- [RAISES]

    mutating func click(_ button: MouseButton, raising request: EventTapRouter.Raise, copying: () -> Data?) -> TapRouting {
        let isHeld = receive(for: request, opening: true, copying: copying)
        clicks[button] = isHeld ? request.id : nil
        return isHeld ? .swallow : .passThrough
    }

    mutating func scroll(_ timing: WheelEvent.Timing, admit: () -> EventTapRouter.Raise?, copying: () -> Data?) -> TapRouting {
        let result = timing.route(wheel, policy: WheelRoutingPolicy()) { _ in admit() }
        wheel = result.capture
        return result.owner.map { owner in receive(for: owner, opening: result.startsSequence, copying: copying) } == true ? .swallow : .passThrough
    }

    private mutating func receive(for request: EventTapRouter.Raise, opening: Bool, copying: () -> Data?) -> Bool {
        let copy = request.deadline.flatMap { _ in copying() }
        let isAdmitted = copy != nil || request.deadline == nil
        missingCopies += isAdmitted ? 0 : 1
        decisions.merge(opening && isAdmitted ? [request.id: .raising(request)] : [:]) { _, next in next }
        raises += opening && isAdmitted ? [request] : []
        append(copy, to: request.id)
        return copy != nil
    }
}
