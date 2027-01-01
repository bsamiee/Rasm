internal import Algorithms
internal import CasePaths
internal import DequeModule
internal import Foundation
internal import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

struct TapReplay: Sendable {
    struct Packet: Sendable {
        let sequence: UUID
        let origin: InstalledTap?
        let data: Data
    }

    @CasePathable fileprivate enum Decision: Sendable {
        case held
        case raising(EventTapRouter.Raise)
        case resolved(submits: Bool)
    }

    var origin: InstalledTap?
    var raises: [EventTapRouter.Raise] = []
    var missingCopies = 0
    private var packets = Deque<Packet>()
    private var sequences: [UUID: (decision: Decision, outstanding: Int)] = [:]
    private var clicks: [MouseButton: UUID] = [:]
    private var wheel: WheelCapture<EventTapRouter.Raise>?

    var buttons: Dictionary<MouseButton, UUID>.Keys { clicks.keys }
    var deadline: Duration? { sequences.values.lazy.compactMap { entry in entry.decision[case: \.raising]?.deadline }.min() }

    func isPending(_ request: EventTapRouter.Raise, at now: Duration) -> Bool {
        sequences[request.id]?.decision[case: \.raising] == request && request.deadline.map { deadline in now < deadline } != false
    }
    func isRaising(_ id: UUID) -> Bool { sequences[id]?.decision.is(\.raising) == true }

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
        case let id?: sequences[id] = sequences[id].flatMap { decision, outstanding in outstanding == 0 ? nil : (decision.is(\.resolved) ? decision : .resolved(submits: submits), outstanding) }
        case nil: ()
        }
    }

    mutating func expire(at now: Duration) { withdraw { request in request.deadline.map { deadline in deadline <= now } == true } }

    mutating func interrupt() {
        wheel = nil
        withdraw { _ in true }
    }

    mutating func withdraw(where isStale: (EventTapRouter.Raise) -> Bool) {
        let stale = sequences.values.compactMap { entry in entry.decision[case: \.raising].flatMap { request in isStale(request) ? request.id : nil } }
        stale.forEach { id in decide(id) }
    }

    mutating func takeReady() -> [Packet] {
        let (ready, discarded) = packets.prefix { packet in sequences[packet.sequence]?.decision.is(\.resolved) == true }.partitioned { packet in
            sequences[packet.sequence]?.decision[case: \.resolved] == false
        }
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
        case .button(let button, .down):
            decide(clicks.removeValue(forKey: button))
            return false
        case .button(let button, let phase):
            return clicks[button].map { id in
                let copied = follow(id, copying: copying)
                clicks[button] = phase == .up || !copied ? nil : id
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
        let receives = result.owner.map { owner in result.startsSequence ? open(owner, copying: copying) : owner.deadline != nil && sequences[owner.id] != nil && follow(owner.id, copying: copying) }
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
