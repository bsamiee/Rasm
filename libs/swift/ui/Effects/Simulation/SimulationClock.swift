internal import Algorithms
internal import MemberwiseInit
internal import Rendering
internal import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct SimulationStep: Hashable, Sendable {
    public let index: Int
    public let time: Double
    public let seconds: Double

    public func states<State>(in pair: [State]) -> (before: State, after: State) { (pair[index == 0 ? 0 : (index + 1) % 2], pair[index % 2]) }

    fileprivate var leavesNoneOut: Bool { abs(time - Double(index) * seconds) <= 0.5 * seconds }

    fileprivate func follows(_ earlier: Self) -> Bool { index > 0 && abs(time - seconds - earlier.time) <= 0.5 * seconds }
}

internal struct SimulationMemory: Sendable {
    let past: (@Sendable (SimulationStep) -> Pass.Plan.Past?)?

    func first(for target: Double, after held: Double = 0, by clock: SimulationClock) -> Double {
        switch past {
        case nil: return 0
        case let past?:
            let asked: (UInt64) -> Pass.Plan.Past? = { tick in past(clock.step(at: Double(tick))) }
            return Double(
                withUnsafePointer(to: asked) { asked in
                    unsafe scheduling_first_frame(
                        UInt64(target), UInt64(held),
                        { asked, tick, carried in
                            let past = unsafe asked?.assumingMemoryBound(to: ((UInt64) -> Pass.Plan.Past?).self).pointee(tick)
                            unsafe carried.pointee = past?.carried ?? 0
                            return UInt32(clamping: past?.pictures ?? 0)
                        }, UnsafeMutableRawPointer(mutating: asked))
                })
        }
    }
}

@MemberwiseInit(.public) public struct SimulationClock: Codable, Hashable, Sendable {
    public var stepsPerSecond: Double = 60
    public var mostSteps: Int = 4
    public var mostLag: Double = 2
    public var loopOverlap: Double = 1

    internal var isValid: Bool { stepsPerSecond.isFinite && stepsPerSecond > 0 && (1...(1 << 20)).contains(mostSteps) && mostLag >= 0 && loopOverlap >= 0 }

    // --- [TICKS]

    private func place(of time: Double) -> Double { max(0, time) * stepsPerSecond }

    internal func tick(reaching time: Double) -> Double { max(0, (place(of: time) - 1e-6).rounded(.up)) }

    private func tick(of step: SimulationStep) -> Double { (step.time * stepsPerSecond).rounded() }

    private func spans(_ time: Double, endingAt step: SimulationStep) -> Bool { tick(of: step) - 1 <= place(of: time) + 1e-6 }

    internal func step(at tick: Double) -> SimulationStep { SimulationStep(index: Int(tick), time: tick / stepsPerSecond, seconds: tick > 0 ? 1 / stepsPerSecond : 0) }

    // --- [TIMELINE]

    internal struct Timeline: Equatable, Sendable {
        enum Move: Equatable, Sendable {
            case restore(slot: Int)
            case take(SimulationStep)
            case keep(slot: Int)
        }

        private struct Reached: Equatable, Sendable {
            let step: SimulationStep
            let run: Int
            let longest: Int?
            private let unseen: UInt64

            var isWhole: Bool { unseen == 0 }

            init(_ step: SimulationStep, after earlier: Self?, isFirst: Bool, remembering memory: SimulationMemory) {
                let isKnown = earlier?.isWhole ?? step.leavesNoneOut
                let past = isKnown ? Pass.Plan.Past(pictures: 1) : memory.past?(step)
                let (counted, carried) = (past?.pictures, past?.carried ?? 0)
                let run = earlier.map { earlier in earlier.run + 1 } ?? 0
                let longest = earlier.map { earlier in earlier.longest.flatMap { longest in counted.map { counted in max(longest, counted) } } } ?? counted
                let decidesRest = counted == 1 || longest.map { longest in run + 1 >= longest } ?? false
                let earlierUnseen = earlier?.unseen ?? (isFirst ? ~carried : .max)
                (self.step, self.run, self.longest) = (step, run, longest)
                unseen = isKnown ? 0 : decidesRest ? earlierUnseen & carried : earlierUnseen
            }

            func serves(from first: Double?, missing missed: ClosedRange<Double>? = nil, by clock: SimulationClock) -> Bool {
                let isUnbroken = first.map { first in clock.tick(of: step) - Double(run) <= first && missed.map { missed in clock.tick(reaching: missed.upperBound) < first } ?? true } ?? false
                return isUnbroken || isWhole && missed.map { missed in step.time < missed.lowerBound } ?? true
            }
        }

        private struct Beginning {
            let timeline: Timeline
            var slot: Int? = nil
            var start: Double? = nil
            var isFirst = false
            var limit: Int
        }

        private var reached: Reached?
        private var kept: [Reached?]

        init(room: Int = 0) { kept = Array(repeating: nil, count: room) }

        var last: SimulationStep? { reached?.step }

        func reaching(_ step: SimulationStep, isFirst: Bool = false, remembering memory: SimulationMemory = SimulationMemory(past: nil)) -> Self {
            standing(on: Reached(step, after: reached.flatMap { earlier in step.follows(earlier.step) ? earlier : nil }, isFirst: isFirst, remembering: memory))
        }

        private func standing(on state: Reached?) -> Self {
            var timeline = self
            timeline.reached = state
            return timeline
        }

        func share(at time: Double, by clock: SimulationClock) -> Double {
            last.map { step in step.index == 0 ? 1 : min(max(0, (1e6 * (clock.place(of: time) - clock.tick(of: step) + 1)).rounded() / 1e6), 1) } ?? 1
        }

        func owed(at time: Double, by clock: SimulationClock) -> Double { last.map { step in max(0, clock.tick(reaching: time) - clock.tick(of: step)) } ?? 0 }

        func isExact(at time: Double, by clock: SimulationClock, missing missed: ClosedRange<Double>? = nil, from first: Double? = nil) -> Bool {
            reached.map { state in owed(at: time, by: clock) == 0 && clock.spans(time, endingAt: state.step) && state.serves(from: first, missing: missed, by: clock) } ?? false
        }

        func whole(before target: Double, by clock: SimulationClock, missing missed: ClosedRange<Double>? = nil, landing: (Double) -> Double) -> Double {
            let states = kept.compactMap(\.self).filter { state in landing(clock.tick(of: state.step)) == clock.tick(of: state.step) } + [reached].compactMap(\.self)
            return states.filter { state in state.serves(from: nil, missing: missed, by: clock) }.map { state in clock.tick(of: state.step) }.filter { tick in tick <= target }.max() ?? 0
        }

        // --- [MOVES]

        func moves(
            to time: Double, by clock: SimulationClock, back frame: Double? = nil, owing owed: Double = 0, taken: Int = 0, remembering memory: SimulationMemory = SimulationMemory(past: nil),
            seeking first: Double? = nil
        ) -> [(move: Move, timeline: Self)] {
            let target = clock.tick(reaching: time)
            let stands = last.flatMap { step in frame.map { frame in clock.spans(max(time, frame), endingAt: step) } } ?? true
            let left = max(0, clock.mostSteps - taken)
            let beginning = first.map { first in sought(at: target, from: first, standing: stands, by: clock, limit: left) } ?? shown(at: target, standing: stands, by: clock, limit: left, remembering: memory)
            switch beginning {
            case nil: return []
            case let beginning?:
                let steps = beginning.timeline.steps(to: target, by: clock, owing: stands ? owed : 0, limit: beginning.limit, startingAt: beginning.start)
                let restored = beginning.slot.map { slot in [(move: Move.restore(slot: slot), timeline: beginning.timeline)] } ?? []
                let turns = steps.reductions((moves: [(move: Move, timeline: Self)](), timeline: beginning.timeline)) { prior, step in prior.timeline.taking(step, isFirst: beginning.isFirst, remembering: memory) }
                return restored + turns.flatMap { turn in turn.moves }
            }
        }

        private func shown(at target: Double, standing stands: Bool, by clock: SimulationClock, limit: Int, remembering memory: SimulationMemory) -> Beginning? {
            func isFar(from held: Double?) -> Bool { held.map { held in target - held > Double(clock.mostSteps) } ?? true }
            let held = stands ? last.map(clock.tick(of:)) : nil
            let nearest = isFar(from: held) ? newest(before: target, by: clock).flatMap { slot, state in clock.tick(of: state.step) > held ?? -1 ? (slot: slot, state: state) : nil } : nil
            let origin = nearest.map { _, state in standing(on: state) } ?? (stands ? self : standing(on: nil))
            let reached = origin.last.map(clock.tick(of:))
            let least = max(reached.map { tick in tick + 1 } ?? 0, target - clock.reach, 0)
            let first = memory.past == nil || !isFar(from: reached) ? nil : memory.first(for: target, after: max(least, 1) - 1, by: clock)
            return first.flatMap { first in first >= least ? Beginning(timeline: standing(on: nil), start: first, isFirst: true, limit: clock.mostSteps) : nil }
                ?? Beginning(timeline: origin, slot: nearest?.slot, limit: stands && nearest == nil ? limit : clock.mostSteps)
        }

        private func sought(at target: Double, from first: Double, standing stands: Bool, by clock: SimulationClock, limit: Int) -> Beginning? {
            let held = reached.flatMap { state in stands && state.serves(from: first, by: clock) ? clock.tick(of: state.step) : nil }
            let isNear = held.map { held in held + 1 >= first && target - held <= max(clock.reach, Double(clock.mostSteps)) } ?? false
            let slot = kept.firstIndex { state in state.map { state in clock.tick(of: state.step) == target && state.serves(from: first, by: clock) } ?? false }
            return switch (isNear, slot) {
            case _ where last == nil || target == first && slot == nil && !isNear: Beginning(timeline: standing(on: nil), start: target, isFirst: target == first, limit: 0)
            case _ where target < first: nil
            case (true, _): Beginning(timeline: self, limit: limit)
            case (false, let slot?): Beginning(timeline: standing(on: kept[slot]), slot: slot, limit: 0)
            case (false, nil): nil
            }
        }

        func next(
            before time: Double, by clock: SimulationClock, isBack: Bool, missing missed: ClosedRange<Double>? = nil, from first: Double? = 0, landing: (Double) -> Double = { tick in tick }
        ) -> Double? {
            let target = clock.tick(reaching: time)
            func isServing(_ state: Reached) -> Bool { state.serves(from: first, missing: missed, by: clock) }
            let states = kept.compactMap(\.self).filter(isServing).map { state in clock.tick(of: state.step) }.filter { tick in tick <= target && landing(tick) == tick }
            let start = (states + [first].compactMap(\.self)).max()
            let held = reached.map { state in (tick: clock.tick(of: state.step), isServing: isServing(state), isAhead: !isBack || clock.spans(time, endingAt: state.step)) }
            func following(_ tick: Double) -> Double? { tick + 1 < target ? tick + 1 : nil }
            let tick: Double? =
                switch held {
                case let held? where held.isServing && held.tick > target && held.isAhead: nil
                case let held? where held.isServing && held.tick <= target && held.tick + 1 >= start ?? 0: following(held.tick)
                case let held? where missed != nil && held.tick <= target && held.tick <= (start ?? 0) + 1: following(held.tick)
                case .some, nil: start.flatMap { start in start < target ? start : nil }
                }
            return tick
        }

        private func steps(to target: Double, by clock: SimulationClock, owing owed: Double, limit: Int, startingAt start: Double?) -> [SimulationStep] {
            let most = Double(clock.mostSteps)
            let held = last.map(clock.tick(of:)) ?? 0
            let gains = owed == 0 || target - held - most < owed
            let first = start ?? max(held, target - max(most, gains ? clock.reach : 0))
            let starting = last == nil ? [SimulationStep(index: 0, time: first / clock.stepsPerSecond, seconds: 0)] : []
            let index = last?.index ?? 0
            let taken = (0..<Int(min(max(0, target - first), Double(limit)))).map { offset in
                SimulationStep(index: index + offset + 1, time: (first + Double(offset + 1)) / clock.stepsPerSecond, seconds: 1 / clock.stepsPerSecond)
            }
            return starting + taken
        }

        private func taking(_ step: SimulationStep, isFirst: Bool, remembering memory: SimulationMemory) -> (moves: [(move: Move, timeline: Self)], timeline: Self) {
            let taken = reaching(step, isFirst: isFirst, remembering: memory)
            let slot = step.index == 0 ? nil : slot(for: step)
            let kept = slot.map { slot in (move: Move.keep(slot: slot), timeline: taken.keeping(in: slot)) }
            return ([(move: Move.take(step), timeline: taken)] + [kept].compactMap(\.self), kept?.timeline ?? taken)
        }

        // --- [HISTORY]

        private func keeping(in slot: Int) -> Self {
            var timeline = self
            timeline.kept[slot] = reached
            return timeline
        }

        private func newest(before target: Double, by clock: SimulationClock) -> (slot: Int, state: Reached)? {
            kept.indexed().compactMap { slot, state in state.map { state in (slot: slot, state: state) } }.filter { entry in clock.tick(of: entry.state.step) <= target }
                .max { one, other in (one.state.step.time, one.state.isWhole ? 1 : 0) < (other.state.step.time, other.state.isWhole ? 1 : 0) }
        }

        private func slot(for step: SimulationStep) -> Int? {
            let held = kept.indexed().compactMap { slot, state in state.map { state in (slot: slot, time: state.step.time) } }.sorted { earlier, later in earlier.time < later.time }
            let times = held.map { entry in entry.time }
            let gaps = zip(times, zip(chain([0.0], times), chain(times.dropFirst().map(Optional.some), [nil]))).map { time, around -> Double in
                let isPast = time <= step.time
                let before = isPast ? around.0 : max(around.0, step.time)
                let after = isPast ? min(around.1 ?? step.time, step.time) : around.1 ?? time
                return (after - before) / max(isPast ? step.time - before : after - step.time, .leastNormalMagnitude)
            }
            return kept.firstIndex(of: nil) ?? zip(held, gaps).min { one, other in one.1 < other.1 }?.0.slot
        }
    }
}

extension SimulationClock { fileprivate var reach: Double { (mostLag * stepsPerSecond).rounded(.down) } }
