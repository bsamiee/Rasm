internal import Algorithms
internal import CasePaths
internal import DequeModule
internal import Foundation
internal import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

struct TapReplay: Sendable {
    struct Packet: Sendable {
        let sequence: UUID?
        let ordered: Bool
        let post: (@Sendable (Data) -> Bool)?
        let data: Data
    }

    struct Batch: Sendable {
        let packets: [Packet]
        let missing: Int
        let raises: [EventTapRouter.Raise]
        let withdrawn: [UUID]
    }

    @CasePathable fileprivate enum Decision: Sendable {
        case held
        case raising(EventTapRouter.Raise)
        case resolved(Bool)
    }

    private enum Wheel: Sendable {
        case filter(Int)
        case desktop(UUID)
    }

    var origin: InstalledTap?
    private(set) var raises: [EventTapRouter.Raise] = []
    private var withdrawn: [UUID] = []
    private var packets = Deque<Packet>()
    private var sequences: [UUID: (decision: Decision, outstanding: Int)] = [:]
    private var clicks: [MouseButton: UUID] = [:]
    private var wheels: [UInt64?: WheelCapture<Wheel>] = [:]
    private var ordered = 0
    private var missingCopies = 0

    var buttons: Dictionary<MouseButton, UUID>.Keys { clicks.keys }
    var isOrdering: Bool { ordered != 0 }
    var deadline: Duration? { sequences.values.lazy.compactMap { $0.decision[case: \.raising]?.deadline }.min() }

    func isPending(_ request: EventTapRouter.Raise, at now: Duration) -> Bool { sequences[request.id]?.decision[case: \.raising] == request && request.deadline.map { now < $0 } != false }

    // --- [RECEIPTS] --------------------------------------------------------------------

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

    private mutating func append(_ data: Data, to id: UUID, opening decision: Decision = .resolved(true), ordered: Bool = false) {
        packets.append(Packet(sequence: id, ordered: ordered, post: origin?.client.replay, data: data))
        sequences[id, default: (decision, 0)].outstanding += 1
        self.ordered += ordered ? 1 : 0
    }

    mutating func order(copying: () -> Data?) -> TapRouting {
        switch copy(using: copying) {
        case let data?:
            packets.append(Packet(sequence: nil, ordered: true, post: origin?.client.replay, data: data))
            ordered += 1
            return .swallow
        case nil: return .passThrough
        }
    }

    mutating func follow(_ id: UUID, ordered: Bool = false, copying: () -> Data?) -> Bool {
        switch copy(using: copying) {
        case let data?:
            append(data, to: id, ordered: ordered)
            return true
        case nil:
            decide(id)
            return false
        }
    }

    mutating func decide(_ id: UUID?, submits: Bool = true) {
        switch (id, id.flatMap { sequences[$0] }) {
        case (let id?, let entry?) where !submits || !entry.decision.is(\.resolved):
            switch entry.decision {
            case .raising: withdrawn.append(id)
            case .held, .resolved: break
            }
            sequences[id] = entry.outstanding == 0 ? nil : (.resolved(submits), entry.outstanding)
        default: break
        }
    }

    mutating func expire(at now: Duration) { withdraw { $0.deadline.map { $0 <= now } == true } }

    mutating func interrupt() {
        wheels.removeAll(keepingCapacity: true)
        clicks = clicks.filter { _, id in sequences[id] != nil }
        withdraw { _ in true }
    }

    mutating func withdraw(where isStale: (EventTapRouter.Raise) -> Bool) {
        let stale = sequences.values.lazy.compactMap { $0.decision[case: \.raising] }.filter(isStale)
        stale.forEach { decide($0.id) }
    }

    mutating func takeBatch() -> Batch? {
        let ready = packets.isEmpty ? [] : takeReady()
        let idle = ready.isEmpty && missingCopies == 0 && raises.isEmpty && withdrawn.isEmpty
        return idle ? nil : Batch(packets: ready, missing: exchange(&missingCopies, with: 0), raises: exchange(&raises, with: []), withdrawn: exchange(&withdrawn, with: []))
    }

    mutating func takeReady() -> [Packet] {
        func submission(_ packet: Packet) -> Bool? {
            switch packet.sequence {
            case let id?: sequences[id]?.decision[case: \.resolved]
            case nil: true
            }
        }
        let (ready, discarded) = packets.prefix { submission($0) != nil }.partitioned { submission($0) == false }
        packets.removeFirst(ready.count + discarded.count)
        completed(discarded)
        return ready
    }

    mutating func completed(_ batch: [Packet]) {
        batch.forEach { packet in
            ordered -= packet.ordered ? 1 : 0
            switch packet.sequence {
            case let id? where sequences[id]?.outstanding == 1: sequences[id] = nil
            case let id?: sequences[id]?.outstanding -= 1
            case nil: break
            }
        }
    }

    // --- [CLICKS] ----------------------------------------------------------------------

    mutating func cancelButtons() {
        let pending = exchange(&clicks, with: [:])
        pending.values.forEach { decide($0, submits: false) }
    }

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
            let id = phase == .up ? clicks.removeValue(forKey: button) : clicks[button]
            return id.map { id in sequences[id] != nil && follow(id, ordered: isOrdering, copying: copying) } ?? false
        default: return false
        }
    }

    // --- [RAISES] ----------------------------------------------------------------------

    mutating func click(_ button: MouseButton, raising request: EventTapRouter.Raise, copying: () -> Data?) -> TapRouting {
        let isHeld = open(request, copying: copying)
        clicks[button] = isHeld ? request.id : nil
        return isHeld ? .swallow : .passThrough
    }

    func owner(of timing: WheelEvent.Timing, sender: UInt64?, policy: WheelRoutingPolicy) -> TapFilters.Owner? {
        switch wheels[sender].flatMap({ timing.route($0, policy: policy) { _ in nil }.owner }) {
        case .filter(let index): .filter(index)
        case .desktop: .desktop
        case nil: nil
        }
    }

    mutating func filtered(_ timing: WheelEvent.Timing, sender: UInt64?, by index: Int?, policy: WheelRoutingPolicy) {
        switch (index, wheels[sender]?.owner) {
        case (nil, .desktop), (nil, nil): break
        default:
            wheels[sender] =
                timing.route(wheels[sender], policy: policy) { previous in
                    replace(previous)
                    return index.map(Wheel.filter)
                }.capture
        }
    }

    mutating func scroll(_ timing: WheelEvent.Timing, sender: UInt64?, policy: WheelRoutingPolicy, admit: () -> EventTapRouter.Raise?, copying: () -> Data?) -> TapRouting {
        let result = timing.route(wheels[sender], policy: policy) { previous in
            replace(previous)
            return admit().flatMap { request in open(request, copying: copying) || request.deadline == nil ? .desktop(request.id) : nil }
        }
        wheels[sender] = result.capture
        switch result.owner {
        case .desktop(let id) where (sequences[id]?.outstanding ?? 0) > 0: return result.startsSequence || follow(id, ordered: true, copying: copying) ? .swallow : .passThrough
        default: return .passThrough
        }
    }

    private mutating func replace(_ previous: Wheel?) {
        switch previous {
        case .desktop(let id): decide(id)
        case .filter, nil: break
        }
    }

    private mutating func open(_ request: EventTapRouter.Raise, copying: () -> Data?) -> Bool {
        let data = request.deadline.flatMap { _ in copy(using: copying) }
        switch data {
        case let data?: append(data, to: request.id, opening: .raising(request), ordered: true)
        case nil where request.deadline == nil: sequences[request.id] = (.raising(request), 0)
        case nil: return false
        }
        raises.append(request)
        return data != nil
    }
}
