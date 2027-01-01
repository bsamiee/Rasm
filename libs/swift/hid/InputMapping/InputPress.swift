internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct InputPress<Action: Codable & Hashable & Sendable>: Sendable {
    private struct Hold: Sendable {
        let index: Int
        let press: UUID
        let repeatAt: Duration?
    }

    let candidate: RuleSnapshot<Action>.Index.Candidate
    private let target: RuleSnapshot<Action>.Index.Candidate
    let event: NormalizedInput
    let outputs: [InputOutput<Action>]
    private(set) var directsMotion: Bool
    var step = DirectionalStep()
    private(set) var interrupted = false
    private(set) var route: InputRouteDecision
    private var active: Bool
    private var held: [Hold] = []
    private var holdAt: Duration?
    private var delayAt: Duration?

    var row: InputBinding<Action> { target.row }
    var timing: InputTiming { target.timing }

    init(_ candidate: RuleSnapshot<Action>.Index.Candidate, event: NormalizedInput, context: InputContext, target: RuleSnapshot<Action>.Index.Candidate? = nil) {
        let binding = target ?? candidate
        self.target = binding
        let row = binding.row
        let settings = binding.timing
        let outputs = binding.outputs(in: context)
        let motion = outputs.contains(where: \.phase.directsMotion)
        let holding = event.edge == .down && outputs.contains { $0.phase == .held }
        let delayed = outputs.contains { $0.phase == .delayed }
        (self.candidate, self.event, self.outputs) = (candidate, event, outputs)
        directsMotion = motion
        active = event.edge == .down
        holdAt = holding ? event.timestamp.deadline(after: settings.longPress) : nil
        delayAt = delayed ? event.timestamp.deadline(after: settings.delay ?? settings.longPress) : nil
        route =
            switch (row.disposition, candidate.row.trigger) {
            case (.pass, _): .pass
            case (.consume, _), (.run, .chord): .consume
            case (.run, _) where outputs.contains(where: { $0.phase == .pressed }): .consume
            case (.run, _) where event.edge != .down: motion || delayed ? .consume : .pass
            case (.run, _) where motion || holding: .deferInput
            case (.run, _) where outputs.allSatisfy({ $0.phase == .doublePress }): .pass
            case (.run, _): .consume
            }
    }

    var deadline: Duration? {
        let first: Duration? =
            switch (holdAt, delayAt) {
            case (let hold?, let delay?): min(hold, delay)
            default: holdAt ?? delayAt
            }
        return held.lazy.compactMap(\.repeatAt).reduce(first) { current, next in min(current ?? next, next) }
    }

    func result(_ input: NormalizedInput, _ emissions: [InputEmission<Action>], routing: InputRouteDecision? = nil, isTerminal: Bool? = nil, interruptsPress: Bool = false) -> InputDecision<Action> {
        InputDecision(row: row.id, event: input, target: row.target, route: routing ?? route, emissions: emissions, opening: event, isTerminal: isTerminal ?? !active, interruptsPress: interruptsPress)
    }

    private var cadence: Duration? { timing.repeatInterval.flatMap { $0 > .zero ? $0 : nil } }

    private mutating func emit(at time: Duration, selecting edge: (Int, InputOutput<Action>) -> InputEdge?) -> [InputEmission<Action>] {
        let holding = holdAt == time
        let delayed = delayAt == time
        directsMotion = directsMotion && !(holding && route == .deferInput)
        holdAt = holding ? nil : holdAt
        delayAt = delayed ? nil : delayAt
        let batch = outputs.enumerated().compactMap { index, output -> (index: Int, edge: InputEdge, press: UUID)? in
            let selected: InputEdge? =
                switch output.phase {
                case .held where holding: .down
                case .delayed where delayed: .pulse
                default: edge(index, output)
                }
            return selected.map { (index, $0, UUID()) }
        }
        let first = cadence.flatMap { interval -> Duration? in
            let delay = timing.repeatDelay ?? interval
            let next = time.deadline(after: delay)
            return delay <= .zero || next > time ? next : nil
        }
        held.append(contentsOf: batch.lazy.compactMap { [outputs] item in item.edge == .down ? Hold(index: item.index, press: item.press, repeatAt: outputs[item.index].repeats ? first : nil) : nil })
        route = batch.isEmpty ? route : .consume
        return batch.map { InputEmission(output: outputs[$0.index], edge: $0.edge, press: $0.press) }
    }

    // --- [INPUT] -----------------------------------------------------------------------

    mutating func begin(double: Bool) -> InputDecision<Action> { respond(to: event, as: .opening(double: double)) }

    private func responds(to direction: InputPhase?) -> Bool { outputs.contains { $0.phase == direction || $0.phase == .changed } }

    mutating func accumulate(_ input: NormalizedInput) -> Bool {
        var next = step
        let ready = responds(to: next.take(input, timing: timing))
        step = ready ? step : next
        return ready
    }

    mutating func move(_ input: NormalizedInput) -> InputDecision<Action> { respond(to: input, as: active ? .movement : .opening(double: false)) }

    mutating func interrupt(at time: Duration) -> InputDecision<Action>? {
        let decision = time >= event.timestamp && !interrupted ? respond(to: timedEvent(at: time), as: .interruption) : nil
        return decision.flatMap { $0.emissions.isEmpty ? nil : $0 }
    }

    private enum Transition {
        case opening(double: Bool)
        case movement
        case interruption
    }

    private mutating func respond(to input: NormalizedInput, as transition: Transition) -> InputDecision<Action> {
        let motion =
            switch transition {
            case .opening, .movement: directsMotion && input.hasMotion && !(route == .deferInput && holdAt == input.timestamp)
            case .interruption: false
            }
        let direction = motion ? step.take(input, timing: timing) : nil
        let committed = motion && responds(to: direction)
        holdAt = committed && route == .deferInput ? nil : holdAt
        let interrupt =
            switch transition {
            case .opening: active && committed
            case .movement: !interrupted && committed
            case .interruption: true
            }
        let following = active && interrupt
        let cancel = interrupt && input.timestamp < event.timestamp.deadline(after: timing.delay ?? timing.longPress)
        let edge: InputEdge = active ? .down : .pulse
        interrupted = interrupted || interrupt
        delayAt = interrupt ? nil : delayAt
        let emitted = emit(at: input.timestamp) { _, output in
            switch (output.phase, transition) {
            case (.pressed, .opening) where !output.lazy, (.doublePress, .opening(double: true)): edge
            case (.pressed, _) where output.lazy && following: .down
            case (.followedBy, _) where following, (.cancelled, _) where cancel, (.changed, _) where motion: .pulse
            default: output.phase == direction ? .pulse : nil
            }
        }
        step = emitted.contains { $0.output.phase.isDirection } ? .cooldown(until: input.timestamp.deadline(after: timing.stepPause)) : step
        let interrupts =
            switch transition {
            case .opening, .movement: row.disposition != .consume && (input.interruptsPress || input.edge == .change && !emitted.isEmpty)
            case .interruption: false
            }
        return result(input, emitted, interruptsPress: interrupts)
    }

    mutating func end(_ input: NormalizedInput) -> InputDecision<Action> {
        let cancelled = input.edge == .cancel
        let releases = held.reversed().map { InputEmission(output: outputs[$0.index], edge: cancelled ? .cancel : .up, press: $0.press) }
        let alone = !interrupted && !releases.contains(where: { $0.output.phase == .held }) && input.timestamp >= event.timestamp && input.timestamp < event.timestamp.deadline(after: timing.tapAlone)
        active = false
        held = []
        holdAt = nil
        delayAt = cancelled ? nil : delayAt
        let pulses = cancelled ? [] : emit(at: input.timestamp) { _, output in output.phase == .released || alone && output.phase == .alone ? .pulse : nil }
        route =
            switch route {
            case .deferInput: cancelled || delayAt != nil ? .consume : .replay
            case .pass, .consume, .replay: route
            }
        return result(input, releases + pulses)
    }

    // --- [TIME] ------------------------------------------------------------------------

    private func timedEvent(at time: Duration) -> NormalizedInput {
        var input = event
        input.timestamp = time
        input.edge = active ? .down : .pulse
        return input
    }

    mutating func repeatInput(_ input: NormalizedInput) -> InputDecision<Action> {
        switch cadence {
        case nil:
            let started = Set(held.lazy.map(\.index))
            let emitted = emit(at: input.timestamp) { index, output in output.repeats && started.contains(index) ? .pulse : nil }
            return result(input, emitted)
        case .some: return result(input, [])
        }
    }

    mutating func advance(to time: Duration) -> InputDecision<Action>? {
        switch deadline {
        case let due? where due <= time:
            let repeats = Set(held.lazy.filter { $0.repeatAt == due }.map(\.index))
            let next = cadence.map { time.deadline(after: $0) }.flatMap { $0 > time ? $0 : nil }
            held = repeats.isEmpty ? held : held.map { $0.repeatAt == due ? Hold(index: $0.index, press: $0.press, repeatAt: next) : $0 }
            let emitted = emit(at: due) { index, _ in repeats.contains(index) ? .pulse : nil }
            return result(timedEvent(at: due), emitted)
        default: return nil
        }
    }
}

enum DirectionalStep: Sendable {
    case idle
    case collecting(start: Duration, distance: SIMD2<Double>)
    case cooldown(until: Duration)

    init() { self = .idle }

    mutating func take(_ input: NormalizedInput, timing: InputTiming) -> InputPhase? {
        let time = input.timestamp
        let delta = input.delta
        let sample: (start: Duration, distance: SIMD2<Double>)
        switch self {
        case .cooldown(let until) where time < until, .collecting(let until, _) where time < until: return nil
        case .collecting(let start, let distance) where time < start.deadline(after: timing.stepPause): sample = (start, distance + delta)
        case .idle, .cooldown, .collecting: sample = (time, delta)
        }
        let (x, y) = (sample.distance.x, sample.distance.y)
        let valid = delta != .zero && x.isFinite && y.isFinite
        self = valid ? .collecting(start: sample.start, distance: sample.distance) : self
        let magnitude = max(abs(x), abs(y))
        let threshold = input.trigger.directionThreshold ?? timing.dragDistance
        let direction: InputPhase = abs(x) >= abs(y) ? (x > 0 ? .right : .left) : (y > 0 ? .down : .up)
        return valid && magnitude > 0 && magnitude >= threshold ? direction : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Duration {
    func deadline(after interval: Duration) -> Duration {
        let sum = attoseconds.addingReportingOverflow(max(interval, .zero).attoseconds)
        return Duration(attoseconds: sum.overflow ? .max : sum.partialValue)
    }
}
