internal import Algorithms
internal import Containers
internal import Encoding
internal import MemberwiseInit
internal import Rendering
internal import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct SimulationStep: Hashable, Sendable {
    public let index: Int
    public let time: Double
    public let seconds: Double

    public func states<State>(in pair: [State]) -> (before: State, after: State) { (pair[index == 0 ? 0 : (index + 1) % 2], pair[index % 2]) }

    func follows(_ earlier: Self) -> Bool { index > 0 && abs(time - seconds - earlier.time) <= 0.5 * seconds }
}

@DefaultedCodable @MemberwiseInit(.public) public struct SimulationClock: Hashable, Sendable {
    public var stepsPerSecond: Double = 60
    public var mostSteps: Int = 4
    public var mostLag: Double = 2
    public var loopOverlap: Double = 1
    public var mostSnapshots: Int = 64

    func reaches(_ time: Double) -> Bool {
        let target = tick(reaching: time)
        return time.isFinite && stepsPerSecond.isFinite && stepsPerSecond > 0 && (1 / stepsPerSecond).isFinite && target < 2 / Double.ulpOfOne && self.time(of: target).isFinite
            && (1...(1 << 20)).contains(mostSteps) && (0..<Double.infinity).contains(mostLag) && (0..<Double.infinity).contains(loopOverlap) && mostSnapshots >= 0
    }

    // --- [TICKS]

    fileprivate var most: Double { Double(mostSteps) }
    fileprivate var reach: Double { max(most, (mostLag * stepsPerSecond).rounded(.down)) }

    fileprivate func place(of time: Double) -> Double { max(0, time) * stepsPerSecond }

    func tick(reaching time: Double) -> Double { max(0, (place(of: time) - 1e-6).rounded(.up)) }

    fileprivate func tick(of step: SimulationStep) -> Double { (step.time * stepsPerSecond).rounded() }

    fileprivate func time(of tick: Double) -> Double { tick / stepsPerSecond }

    fileprivate func spans(_ time: Double, endingAt step: SimulationStep) -> Bool { tick(of: step) - 1 <= place(of: time) + 1e-6 }

    fileprivate func step(_ index: Int, at tick: Double) -> SimulationStep { SimulationStep(index: index, time: time(of: tick), seconds: index > 0 ? 1 / stepsPerSecond : 0) }

    func step(reaching time: Double) throws(RenderingError) -> SimulationStep {
        try RenderingError.require(reaches(time), .parameters)
        let tick = tick(reaching: time)
        return step(Int(tick), at: tick)
    }

    fileprivate func first(for target: Double, after held: Double, remembering past: @escaping (SimulationStep) throws(RenderingError) -> Pass.Plan.Past) throws(RenderingError) -> Double {
        var asked = Asked { tick throws(RenderingError) in
            let past = try past(step(Int(tick), at: Double(tick)))
            return (try RenderingError.require(UInt32(exactly: past.pictures ?? 0), or: .unmet(.capacity(past.pictures ?? 0, limit: Int(UInt32.max)))), past.carried)
        }
        let found = withUnsafeMutablePointer(to: &asked) { asked in
            unsafe scheduling_first_frame(
                UInt64(target), UInt64(held),
                { asked, tick, carried in
                    let answer = unsafe asked.unsafelyUnwrapped.assumingMemoryBound(to: Asked.self).pointee.answer(at: tick)
                    unsafe carried.pointee = answer.carried
                    return answer.pictures
                }, asked)
        }
        try asked.failure?.raise()
        return Double(found)
    }
}

private struct Asked {
    let past: (UInt64) throws(RenderingError) -> (pictures: UInt32, carried: UInt64)
    private(set) var failure: RenderingError?

    init(_ past: @escaping (UInt64) throws(RenderingError) -> (pictures: UInt32, carried: UInt64)) { self.past = past }

    mutating func answer(at tick: UInt64) -> (pictures: UInt32, carried: UInt64) {
        let last: (pictures: UInt32, carried: UInt64) = (1, 0)
        switch (failure, Result { () throws(RenderingError) in try past(tick) }) {
        case (nil, .success(let answer)): return answer
        case (nil, .failure(let error)):
            failure = error
            return last
        case (.some, _): return last
        }
    }
}

struct StageTime: Editable, Sendable {
    var root = ComputeEffectSession.Identity.root
    var shift = 0.0
    var turn: Int? = nil
    var place = ComputeEffectSession.Identity.root
    var paced: (@Sendable (Double) -> Double)? = nil
    var played: (time: @Sendable (Double) -> Double, isRising: Bool)? = nil

    func shown(at screen: Double) -> Double { paced?(screen) ?? screen }

    func time(at screen: Double) -> Double {
        let own = shown(at: screen) - shift
        return played?.time(own) ?? own
    }

    fileprivate func screen(reaching time: Double, until last: Double) -> Double {
        let zero = shown(at: 0)
        let led = min(0, shift - zero)
        let first = shown(at: led) < zero ? led : 0
        let spans = sequence(first: (before: first, after: last)) { bounds -> (before: Double, after: Double)? in
            let middle = max(bounds.before.nextUp, min(bounds.after.nextDown, 0.5 * bounds.before + 0.5 * bounds.after))
            return self.time(at: middle) >= time ? (bounds.before, middle) : (middle, bounds.after)
        }
        return switch (self.time(at: first) >= time, self.time(at: last) >= time) {
        case _ where played?.isRising == false: last
        case (true, _): first
        case (false, false): last
        case (false, true) where !first.isFinite || !last.isFinite: last
        case (false, true): spans.first { span in span.before.nextUp >= span.after }?.after ?? last
        }
    }
}

// --- [COURSE]

struct SolverCourse: Sendable {
    struct State: Sendable {
        let step: SimulationStep
        var start: Double
        var whole = Double.infinity

        func serves(from first: Double) -> Bool { start <= first || whole <= step.time }
    }

    struct Way: Sendable {
        var slot: Int? = nil
        var begins = false
        var counts = true
        var whole = Double.infinity
        let next: Double
    }

    struct Mark: Hashable, Sendable {
        let held: SimulationStep?
        let spans: [Double?]
        let kept: [SimulationStep?]
        let isTurn: Bool?
    }

    private struct Search: Sendable {
        let screen: Double
        let goal: Double
        let clock: SimulationClock
        var first: Double? = nil
        var asked: Double? = nil
        var isTurn = false
    }

    private(set) var clock: SimulationClock
    private(set) var reached: State?
    private(set) var kept: [State?] = []
    var origin: (memory: SolverMemory, extent: [Int])? = nil
    private(set) var aim = -Double.infinity
    private var screen: Double? = nil
    private var stage = StageTime()
    private var time = 0.0
    private var owed = 0.0
    private var taken = 0
    private var forgets = false
    private var search: Search? = nil

    init(by clock: SimulationClock = SimulationClock(), from reached: State? = nil, keeping room: Int = 0) { (self.clock, self.reached, kept) = (clock, reached, Array(repeating: nil, count: room)) }

    private var held: Double? { reached.map { state in clock.tick(of: state.step) } }

    var mark: Mark { Mark(held: reached?.step, spans: [reached?.start, reached?.whole, search?.first, search?.asked], kept: kept.map { state in state?.step }, isTurn: search?.isTurn) }

    var behind: Double { held.map { held in max(0, clock.tick(reaching: time) - held) } ?? 0 }

    func share(at time: Double) -> Double {
        let passed: Double = held.map { held in clock.place(of: time) - held + 1 } ?? 1
        let share: Double = (1e6 * passed).rounded() / 1e6
        return reached?.step.index == 0 ? 1 : min(max(0, share), 1)
    }

    func isExact(at time: Double) -> Bool { reached.map { state in clock.spans(time, endingAt: state.step) && clock.tick(of: state.step) >= clock.tick(reaching: time) && isWhole(state) } ?? false }

    func isAhead(of time: Double, by clock: SimulationClock) -> Bool { reached.map { state in !clock.spans(time, endingAt: state.step) && isWhole(state) } ?? false }

    private func isWhole(_ state: State) -> Bool { state.serves(from: screen == nil ? 0 : clock.time(of: search?.first ?? 0)) }

    private func restarted(at step: SimulationStep) -> State { State(step: step, start: clock.time(of: clock.tick(of: step) + 1)) }

    // --- [WAYS]

    mutating func begin(at time: Double, aiming aim: Double, by clock: SimulationClock, on stage: StageTime, toward screen: Double? = nil, again: Bool = false, backTo latest: Double? = nil) {
        let backlog = behind
        reached = reached.flatMap { state in
            let isKept: Bool = latest.map { latest in clock.spans(latest, endingAt: state.step) } ?? true
            return isKept ? state : nil
        }
        owed = again ? owed : reached == nil ? 0 : backlog
        (self.time, taken) = again ? (max(self.time, time), taken) : (time, 0)
        (self.clock, self.stage, self.aim, self.screen) = (clock, stage, aim, screen)
        let isTurn = again && search?.isTurn == true
        search?.isTurn = isTurn
    }

    mutating func way(to time: Double, needed isNeeded: Bool = false, remembering past: (@Sendable (SimulationStep) throws(RenderingError) -> Pass.Plan.Past)? = nil) throws(RenderingError) -> Way? {
        forgets = past != nil
        let target = clock.tick(reaching: time)
        switch screen {
        case let screen?: return try sought(at: target, toward: screen, needed: isNeeded, remembering: past)
        case nil: return try shown(at: target, remembering: past)
        }
    }

    private mutating func sought(
        at target: Double, toward screen: Double, needed isNeeded: Bool, remembering past: (@Sendable (SimulationStep) throws(RenderingError) -> Pass.Plan.Past)?
    ) throws(RenderingError) -> Way? {
        var search = search(toward: screen, for: clock.tick(reaching: aim))
        let start: Double =
            switch (search.first, past) {
            case (let known?, _): known
            case (nil, let past?): try first(toward: search.goal, remembering: past)
            case (nil, nil): 0
            }
        let way = resumed(to: target, from: start, in: search)
        search.first = start
        let isDue: Bool = search.asked.map { asked in target >= asked } ?? (target == way?.next)
        let isNear: Bool = way.map { way in !way.begins || target - way.next < clock.reach } ?? false
        search.isTurn = search.isTurn || isDue || isNeeded && isNear
        let next = way.flatMap { way in search.isTurn && way.next <= target ? way : nil }
        self.search = search
        return next ?? (reached == nil ? Way(begins: true, counts: false, next: target) : nil)
    }

    private func shown(at target: Double, remembering past: (@Sendable (SimulationStep) throws(RenderingError) -> Pass.Plan.Past)?) throws(RenderingError) -> Way {
        func isFar(_ tick: Double?) -> Bool { tick.map { tick in target - tick > clock.most } ?? true }
        let slot = isFar(held) ? newest(after: held, until: target) { _ in true } : nil
        let from = slot?.tick ?? held
        let least = max(from.map { from in from + 1 } ?? 0, target - clock.reach, 0)
        let first = try past.flatMap { past throws(RenderingError) in try isFar(from) ? clock.first(for: target, after: max(least, 1) - 1, remembering: past) : nil }
        let left: Double = target - (from ?? 0) - clock.most
        let lag = owed == 0 || left < owed ? clock.reach : clock.most
        return switch (first, from) {
        case (let first?, _) where first >= least: Way(begins: true, whole: clock.time(of: target), next: first)
        case (_, let from?): Way(slot: slot?.index, next: max(from, target - lag) + 1)
        case (_, nil): Way(begins: true, next: max(0, target - lag))
        }
    }

    private func resumed(to target: Double, from first: Double, in search: Search) -> Way? {
        func serves(_ state: State) -> Bool { state.serves(from: clock.time(of: first)) }
        let held = reached.flatMap { state in serves(state) ? clock.tick(of: state.step) : nil }
        let slot = newest(after: held, until: target, where: serves)
        return switch (slot, held) {
        case (nil, let held?) where held >= target: nil
        case (let slot?, _) where slot.tick + 1 >= first: Way(slot: slot.index, next: slot.tick + 1)
        case (nil, let held?) where held + 1 >= first: Way(next: held + 1)
        case _: Way(begins: true, whole: clock.time(of: search.goal), next: first)
        }
    }

    func steps(along way: Way, until time: Double, needed isNeeded: Bool? = nil) -> some RandomAccessCollection<SimulationStep> {
        let last: State? = way.slot.flatMap { slot in kept[slot] } ?? reached
        let index = way.begins ? 0 : last.map { state in state.step.index + 1 } ?? 0
        let owed: Double = clock.tick(reaching: time) - way.next + 1
        let limit: Double =
            switch (isNeeded, way.begins) {
            case (true?, false): owed
            case (.some, _): clock.reach
            case (nil, _): max(0, clock.most - Double(taken))
            }
        let count = Int(max(0, min(owed, way.begins ? limit + 1 : limit)))
        return (0..<count).lazy.map { [clock] offset in clock.step(index + offset, at: way.next + Double(offset)) }
    }

    // --- [SEEKING]

    private func search(toward screen: Double, for goal: Double) -> Search {
        search.flatMap { search in (search.screen, search.goal, search.clock) == (screen, goal, clock) ? search : nil } ?? Search(screen: screen, goal: goal, clock: clock)
    }

    private func first(toward goal: Double, remembering past: @escaping @Sendable (SimulationStep) throws(RenderingError) -> Pass.Plan.Past) throws(RenderingError) -> Double {
        let ticks = chain([reached], kept).lazy.compacted().filter { state in state.serves(from: 0) }.map { state in clock.tick(of: state.step) }
        let whole = ticks.filter { tick in tick <= goal }.max() ?? 0
        let found = try clock.first(for: goal, after: whole, remembering: past)
        return found > whole ? found : 0
    }

    mutating func next(toward screen: Double, looping seconds: Double?) -> Double? {
        let time = stage.time(at: screen)
        let goal = clock.tick(reaching: time)
        var search = search(toward: screen, for: goal)
        var seen = self
        seen.begin(at: time, aiming: time, by: clock, on: stage, toward: screen, backTo: time < aim ? time : nil)
        let way = seen.resumed(to: goal, from: search.first ?? 0, in: search)
        let isKnown = search.first != nil || !forgets || way?.begins != true
        let round: Double = seconds.map { seconds in (stage.shown(at: screen) / seconds).rounded(.down) } ?? 0
        let isShown = stage.turn.map { turn in Double(turn) >= round } ?? true
        let next = way.map { way in stage.screen(reaching: clock.time(of: way.next), until: screen) }
        search.asked = isKnown ? way?.next ?? goal + 1 : nil
        self.search = search
        return isKnown && isShown ? next : nil
    }

    // --- [STATES]

    mutating func leave() { reached = nil }

    mutating func restore(_ slot: Int) { reached = kept[slot] }

    mutating func keep(in slot: Int) { kept[slot] = reached }

    mutating func take(_ step: SimulationStep, along way: Way? = nil, isExact: Bool) {
        let earlier = reached.flatMap { state in step == state.step || step.follows(state.step) ? state : nil }
        let next = State(step: step, start: earlier?.start ?? step.time, whole: earlier?.whole ?? way?.whole ?? .infinity)
        reached = isExact ? next : restarted(at: step)
        taken += step.index > 0 ? 1 : 0
    }

    func moved(from memory: SolverMemory, over extent: [Int], keeping room: Int) -> Self {
        var course = self
        course.origin = reached.flatMap { _ in origin ?? (memory: memory, extent: extent) }
        (course.reached, course.kept) = (reached.map { state in restarted(at: state.step) }, Array(repeating: nil, count: room))
        return course
    }

    private func newest(after held: Double?, until target: Double, where fits: (State) -> Bool) -> (index: Int, tick: Double)? {
        let slots = kept.indexed().compactMap { index, state in state.flatMap { state in fits(state) ? (index: index, tick: clock.tick(of: state.step)) : nil } }
        return slots.lazy.filter { slot in slot.tick > held ?? -1 && slot.tick <= target }.max { one, other in one.tick < other.tick }
    }

    func slot(for step: SimulationStep) -> Int? {
        switch (step.index, kept.firstIndex(where: { state in state == nil })) {
        case (0, _): return nil
        case (_, let slot?): return slot
        case (_, nil):
            let held = kept.indexed().compactMap { slot, state in state.map { state in (slot: slot, time: state.step.time) } }.sorted { earlier, later in earlier.time < later.time }
            let gaps = held.indices.lazy.map { (index: Int) -> (slot: Int, gap: Double) in
                let entry = held[index]
                let isPast = entry.time <= step.time
                let previous: Double = index == held.startIndex ? 0 : held[index - 1].time
                let next: Double? = index + 1 < held.endIndex ? held[index + 1].time : nil
                let before = isPast ? previous : max(previous, step.time)
                let after: Double = isPast ? min(next ?? step.time, step.time) : next ?? entry.time
                let distance: Double = isPast ? step.time - before : after - step.time
                return (entry.slot, (after - before) / max(distance, .leastNormalMagnitude))
            }
            return gaps.min { one, other in one.gap < other.gap }?.slot
        }
    }
}
