internal import Algorithms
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

        var submission: Bool? {
            switch self {
            case .resolved(let submits): submits
            case .held, .raising: nil
            }
        }
    }

    var origin: InstalledTap?
    var raises: [EventTapRouter.Raise] = []
    var missingCopies = 0
    private var packets = Deque<Packet>()
    private var sequences: [UUID: (decision: Decision, outstanding: Int)] = [:]
    private var clicks: [MouseButton: UUID] = [:]
    private var wheel: WheelCapture<EventTapRouter.Raise>?

    var buttons: Set<MouseButton> { Set(clicks.keys) }
    var deadline: Duration? { sequences.values.lazy.compactMap(\.decision.request?.deadline).min() }

    func isPending(_ request: EventTapRouter.Raise, at now: Duration) -> Bool { sequences[request.id]?.decision.request == request && request.deadline.map { deadline in now < deadline } != false }
    func isRaising(_ id: UUID) -> Bool { sequences[id]?.decision.request != nil }

    // --- [RECEIPTS]

    mutating func copy(using copying: () -> Data?) -> Data? {
        let data = copying()
        missingCopies += data == nil ? 1 : 0
        return data
    }

    mutating func hold(copying: () -> Data?) -> UUID? {
        copy(using: copying).map { data in
            let id = UUID()
            append(data, to: id, opening: .held)
            return id
        }
    }

    private mutating func append(_ data: Data, to id: UUID, opening decision: Decision = .resolved(submits: true)) {
        packets.append(Packet(sequence: id, origin: origin, data: data))
        sequences[id, default: (decision, 0)].outstanding += 1
    }

    mutating func follow(_ id: UUID, copying: () -> Data?) -> Bool {
        switch copy(using: copying) {
        case let data?:
            append(data, to: id)
            return true
        case nil:
            decide(id)
            return false
        }
    }

    mutating func decide(_ id: UUID?, submits: Bool = true) {
        switch id {
        case let id?:
            sequences[id] = sequences[id].flatMap { decision, outstanding in
                outstanding == 0 ? nil : (decision.submission == nil ? .resolved(submits: submits) : decision, outstanding)
            }
        case nil: ()
        }
    }

    mutating func expire(at now: Duration) { withdraw { request in request.deadline.map { deadline in deadline <= now } == true } }

    mutating func interrupt() {
        wheel = nil
        withdraw { _ in true }
    }

    mutating func withdraw(where isStale: (EventTapRouter.Raise) -> Bool) {
        let stale = sequences.values.compactMap(\.decision.request).filter(isStale)
        stale.forEach { request in decide(request.id) }
    }

    mutating func takeReady() -> [Packet] {
        let (ready, discarded) = packets.prefix { packet in sequences[packet.sequence]?.decision.submission != nil }.partitioned { packet in sequences[packet.sequence]?.decision.submission == false }
        packets.removeFirst(ready.count + discarded.count)
        discarded.forEach { packet in completed(packet.sequence) }
        return ready
    }

    mutating func completed(_ id: UUID) {
        sequences[id]?.outstanding -= 1
        switch sequences[id]?.outstanding {
        case 0?:
            sequences[id] = nil
            clicks = clicks.filter { _, held in held != id }
        default: ()
        }
    }

    // --- [CLICKS]

    mutating func replay(_ press: Data?, for button: MouseButton, releasedBy sample: TapEventSample?) {
        let isRelease = sample?.buttonChange == .button(button, .up)
        switch (press, isRelease, sample?.data) {
        case (let down?, true, let up?):
            let id = UUID()
            append(down, to: id)
            append(up, to: id)
        case (let down?, false, _):
            let id = UUID()
            clicks[button] = id
            append(down, to: id)
        case (_?, true, nil): missingCopies += 1
        case (nil, _, _): ()
        }
    }

    mutating func follow(_ sample: TapEventSample, copying: () -> Data?) -> Bool {
        switch sample.buttonChange {
        case .button(let button, let phase):
            return clicks[button].map { id in
                let copied = phase != .down && follow(id, copying: copying)
                clicks[button] = phase == .up || !copied ? nil : id
                decide(phase == .down ? id : nil)
                return copied
            } ?? false
        default: return false
        }
    }

    // --- [RAISES]

    mutating func click(_ button: MouseButton, raising request: EventTapRouter.Raise, copying: () -> Data?) -> TapRouting {
        let isHeld = open(request, copying: copying)
        clicks[button] = isHeld ? request.id : nil
        return isHeld ? .swallow : .passThrough
    }

    mutating func scroll(_ timing: WheelEvent.Timing, policy: WheelRoutingPolicy, admit: () -> EventTapRouter.Raise?, copying: () -> Data?) -> TapRouting {
        let result = timing.route(wheel, policy: policy) { previous in
            decide(previous?.id)
            return admit()
        }
        wheel = result.capture
        let receives = result.owner.map { owner in
            result.startsSequence ? open(owner, copying: copying) : owner.deadline != nil && sequences[owner.id] != nil && follow(owner.id, copying: copying)
        }
        return receives == true ? .swallow : .passThrough
    }

    private mutating func open(_ request: EventTapRouter.Raise, copying: () -> Data?) -> Bool {
        let data = request.deadline.flatMap { _ in copy(using: copying) }
        switch data {
        case let data?: append(data, to: request.id, opening: .raising(request))
        case nil where request.deadline == nil: sequences[request.id] = (.raising(request), 0)
        case nil: return false
        }
        raises.append(request)
        return data != nil
    }
}
