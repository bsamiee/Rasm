internal import Algorithms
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

    struct Press: Sendable {
        let button: MouseButton
        let data: Data

        func submit(through replay: inout TapReplay, releasedBy sample: TapEventSample? = nil) {
            let id = UUID()
            switch (sample?.buttonChange == .button(button, .up), sample?.data) {
            case (true, let release?): [data, release].forEach { copy in replay.append(copy, to: id) }
            case (false, _):
                replay.clicks[button] = id
                replay.append(data, to: id)
            case (true, nil): replay.missingCopies += 1
            }
        }
    }

    enum FocusAction: Equatable, Sendable {
        case readFocus
        case raise(within: Duration)
    }

    private struct Submission: Sendable {
        var submits: Bool?
        var outstanding = 0

        mutating func decide(_ isSubmitted: Bool, overriding: Bool) { submits = submits == false && !overriding ? false : isSubmitted }
    }

    private enum Wheel: Sendable {
        case filter(Int)
        case desktop(UUID)

        var owner: (filter: TapFilters.Owner, sequence: UUID?) {
            switch self {
            case .filter(let index): (.filter(index), nil)
            case .desktop(let id): (.desktop, id)
            }
        }
    }

    var origin: InstalledTap?
    private(set) var raises: [EventTapRouter.Raise] = []
    private var withdrawn: [UUID] = []
    private var packets = Deque<Packet>()
    private var pending: [UUID?: EventTapRouter.Raise] = [:]
    private var sequences: [UUID?: Submission] = [:]
    private var clicks: [MouseButton: UUID] = [:]
    private var wheels: [UInt64?: WheelCapture<Wheel>] = [:]
    private var ordered = 0
    private var missingCopies = 0

    var buttons: Dictionary<MouseButton, UUID>.Keys { clicks.keys }
    var isOrdering: Bool { ordered != 0 }
    var deadline: Duration? { pending.values.lazy.compactMap(\.deadline).min() }

    func focusAction(for request: EventTapRouter.Raise, at now: Duration) -> FocusAction? {
        switch request.deadline {
        case _ where pending[request.id] != request: nil
        case nil: .readFocus
        case let end?: now < end ? .raise(within: end - now) : nil
        }
    }

    // --- [EVENTS]

    mutating func copy(using copying: () -> Data?) -> Data? {
        let data = copying()
        missingCopies += data == nil ? 1 : 0
        return data
    }

    mutating func hold(_ id: UUID = UUID(), ordered: Bool = false, copying: () -> Data?) -> UUID? {
        copy(using: copying).map { data in
            append(data, to: id, submitting: nil, ordered: ordered)
            return id
        }
    }

    private mutating func append(_ data: Data, to id: UUID?, submitting submits: Bool? = true, ordered: Bool = false) {
        packets.append(Packet(sequence: id, ordered: ordered, post: origin?.client.replay, data: data))
        sequences[id, default: Submission(submits: submits)].outstanding += 1
        self.ordered += ordered ? 1 : 0
    }

    mutating func order(copying: () -> Data?) -> TapRouting {
        copy(using: copying).map { data in
            append(data, to: nil, ordered: true)
            return .swallow
        } ?? .passThrough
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
        let raise = pending.removeValue(forKey: id)
        withdrawn += raise.map { request in [request.id] } ?? []
        sequences[id]?.decide(submits, overriding: raise != nil)
    }

    mutating func expire(at now: Duration) { withdraw { $0.deadline.map { $0 <= now } == true } }

    mutating func interrupt() {
        wheels.removeAll(keepingCapacity: true)
        clicks = clicks.filter { _, id in sequences[id] != nil }
        withdraw { _ in true }
    }

    mutating func withdraw(where isStale: (EventTapRouter.Raise) -> Bool) { pending.values.filter(isStale).forEach { decide($0.id) } }

    mutating func takeBatch() -> Batch? {
        let ready = packets.isEmpty ? [] : takeReady()
        let idle = ready.isEmpty && missingCopies == 0 && raises.isEmpty && withdrawn.isEmpty
        return idle ? nil : Batch(packets: ready, missing: exchange(&missingCopies, with: 0), raises: exchange(&raises, with: []), withdrawn: exchange(&withdrawn, with: []))
    }

    mutating func takeReady() -> [Packet] {
        func submits(_ packet: Packet) -> Bool? { sequences[packet.sequence].flatMap(\.submits) }
        let (ready, discarded) = packets.prefix { submits($0) != nil }.partitioned { submits($0) == false }
        packets.removeFirst(ready.count + discarded.count)
        completed(discarded)
        return ready
    }

    mutating func completed(_ batch: [Packet]) {
        ordered -= batch.count(where: \.ordered)
        batch.forEach { packet in
            sequences[packet.sequence]?.outstanding -= 1
            sequences[packet.sequence] = sequences[packet.sequence].flatMap { open in open.outstanding > 0 ? open : nil }
        }
    }

    // --- [CLICKS]

    mutating func cancelButtons() { exchange(&clicks, with: [:]).values.forEach { decide($0, submits: false) } }

    mutating func follow(_ sample: TapEventSample, copying: () -> Data?) -> Bool {
        switch sample.buttonChange {
        case .button(let button, .down):
            decide(clicks.removeValue(forKey: button))
            return false
        case .button(let button, let phase):
            let id = phase == .up ? clicks.removeValue(forKey: button) : clicks[button]
            return id.map { id in sequences[id] != nil && follow(id, ordered: isOrdering, copying: copying) } ?? false
        case .cancelled, nil: return false
        }
    }

    // --- [RAISES]

    mutating func click(_ button: MouseButton, raising request: EventTapRouter.Raise, copying: () -> Data?) -> TapRouting {
        let isHeld = open(request, copying: copying)
        clicks[button] = isHeld ? request.id : nil
        return isHeld ? .swallow : .passThrough
    }

    func owner(of timing: WheelEvent.Timing, sender: UInt64?, policy: WheelRoutingPolicy) -> TapFilters.Owner? {
        wheels[sender].flatMap { held in timing.route(held, policy: policy) { _ in nil }.owner }?.owner.filter
    }

    mutating func filtered(_ timing: WheelEvent.Timing, sender: UInt64?, by index: Int?, policy: WheelRoutingPolicy) {
        let held = wheels[sender]
        let isFiltered = index != nil || held.map { capture in capture.owner.owner.sequence == nil } == true
        wheels[sender] =
            isFiltered
            ? timing.route(held, policy: policy) { previous in
                decide(previous?.owner.sequence)
                return index.map(Wheel.filter)
            }.capture : held
    }

    mutating func scroll(_ timing: WheelEvent.Timing, sender: UInt64?, policy: WheelRoutingPolicy, raising request: () -> EventTapRouter.Raise?, copying: () -> Data?) -> TapRouting {
        let result = timing.route(wheels[sender], policy: policy) { previous in
            decide(previous?.owner.sequence)
            return request().flatMap { request in open(request, copying: copying) || request.deadline == nil ? .desktop(request.id) : nil }
        }
        wheels[sender] = result.capture
        let held = result.owner?.owner.sequence.flatMap { id in (sequences[id]?.outstanding ?? 0) > 0 ? id : nil }
        return held.map { id in result.startsSequence || follow(id, ordered: true, copying: copying) } == true ? .swallow : .passThrough
    }

    private mutating func open(_ request: EventTapRouter.Raise, copying: () -> Data?) -> Bool {
        let isHeld = request.deadline.flatMap { _ in hold(request.id, ordered: true, copying: copying) } != nil
        let isOpen = isHeld || request.deadline == nil
        pending[request.id] = isOpen ? request : nil
        raises += isOpen ? [request] : []
        return isHeld
    }
}
