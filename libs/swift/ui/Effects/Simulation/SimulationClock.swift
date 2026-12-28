internal import Algorithms
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct SimulationStep: Hashable, Sendable {
    public let index: Int
    public let time: Double
    public let seconds: Double

    public func states<State>(in pair: [State]) -> (before: State, after: State) { (pair[index == 0 ? 0 : (index + 1) % 2], pair[index % 2]) }
}

@MemberwiseInit(.public) public struct SimulationClock: Codable, Hashable, Sendable {
    public var stepsPerSecond: Double = 60
    public var mostSteps: Int = 4
    public var mostLag: Double = 2
    public var loopOverlap: Double = 1

    internal var isValid: Bool { stepsPerSecond.isFinite && stepsPerSecond > 0 && (1...(1 << 20)).contains(mostSteps) && mostLag >= 0 && loopOverlap >= 0 }

    // --- [TICKS]

    private func place(of time: Double) -> Double { max(0, time) * stepsPerSecond }

    private func tick(reaching time: Double) -> Double { max(0, (place(of: time) - 1e-6).rounded(.up)) }

    private func tick(of step: SimulationStep) -> Double { (step.time * stepsPerSecond).rounded() }

    private func spans(_ time: Double, endingAt step: SimulationStep) -> Bool { tick(of: step) - 1 <= place(of: time) + 1e-6 }

    private func leavesNoneOut(_ step: SimulationStep) -> Bool { Double(step.index) == tick(of: step) }

    // --- [TIMELINE]

    internal struct Timeline: Equatable, Sendable {
        enum Move: Equatable, Sendable {
            case restore(slot: Int)
            case take(SimulationStep)
            case keep(slot: Int)
        }

        private(set) var last: SimulationStep?
        private var kept: [SimulationStep?]

        init(room: Int = 0) { kept = Array(repeating: nil, count: room) }

        func reaching(_ step: SimulationStep) -> Self {
            var timeline = self
            timeline.last = step
            return timeline
        }

        func share(at time: Double, by clock: SimulationClock) -> Double {
            last.map { step in step.index == 0 ? 1 : min(max(0, (1e6 * (clock.place(of: time) - clock.tick(of: step) + 1)).rounded() / 1e6), 1) } ?? 1
        }

        func owed(at time: Double, by clock: SimulationClock) -> Double { last.map { step in max(0, clock.tick(reaching: time) - clock.tick(of: step)) } ?? 0 }

        func isExact(at time: Double, by clock: SimulationClock, missing missed: Double? = nil) -> Bool {
            last.map { step in owed(at: time, by: clock) == 0 && clock.spans(time, endingAt: step) && clock.leavesNoneOut(step) && missed == nil } ?? false
        }

        func moves(to time: Double, by clock: SimulationClock, back frame: Double? = nil, owing owed: Double = 0, taken: Int = 0) -> [(move: Move, timeline: Self)] {
            let stands = last.flatMap { step in frame.map { frame in clock.spans(max(time, frame), endingAt: step) } } ?? true
            let (origin, slot): (Self, Int?) = stands ? (self, nil) : returned(to: time, by: clock)
            let steps = origin.steps(to: time, by: clock, owing: stands ? owed : 0, limit: stands ? max(0, clock.mostSteps - taken) : clock.mostSteps)
            let restored = slot.map { slot in [(move: Move.restore(slot: slot), timeline: origin)] } ?? []
            let turns = steps.reductions((moves: [(move: Move, timeline: Self)](), timeline: origin)) { prior, step in prior.timeline.taking(step) }
            return restored + turns.flatMap { turn in turn.moves }
        }

        func next(before time: Double, by clock: SimulationClock, isBack: Bool, missing missed: Double? = nil) -> Double? {
            let target = clock.tick(reaching: time)
            func isWhole(_ step: SimulationStep) -> Bool { clock.leavesNoneOut(step) && step.time < missed ?? .infinity }
            let tick: Double? = last.flatMap { step in
                let held = clock.tick(of: step)
                let origin = kept.compactMap(\.self).filter(isWhole).map { step in clock.tick(of: step) }.filter { tick in tick <= target }.max() ?? 0
                return switch (isWhole(step), held <= target) {
                case (true, true): held + 1 < target ? held + 1 : nil
                case (true, false) where !isBack || clock.spans(time, endingAt: step): nil
                case (true, false), (false, _): origin < min(held - 1, target) ? origin : nil
                }
            }
            return tick.map { tick in tick / clock.stepsPerSecond }
        }

        private func steps(to time: Double, by clock: SimulationClock, owing owed: Double, limit: Int) -> [SimulationStep] {
            let target = clock.tick(reaching: time)
            let most = Double(clock.mostSteps)
            let held = last.map { step in clock.tick(of: step) } ?? 0
            let gains = owed == 0 || target - held - most < owed
            let reach = max(most, gains ? (clock.mostLag * clock.stepsPerSecond).rounded(.down) : 0)
            let first = max(held, target - reach)
            let start = last == nil ? [SimulationStep(index: 0, time: first / clock.stepsPerSecond, seconds: 0)] : []
            let index = last?.index ?? 0
            let count = Int(min(max(0, target - first), Double(limit)))
            let taken = (0..<count).map { offset in
                SimulationStep(index: index + offset + 1, time: (first + Double(offset + 1)) / clock.stepsPerSecond, seconds: 1 / clock.stepsPerSecond)
            }
            return start + taken
        }

        private func taking(_ step: SimulationStep) -> (moves: [(move: Move, timeline: Self)], timeline: Self) {
            let taken = reaching(step)
            let slot = step.index == 0 ? nil : slot(for: step)
            let kept = slot.map { slot in (move: Move.keep(slot: slot), timeline: taken.keeping(step, in: slot)) }
            return ([(move: Move.take(step), timeline: taken)] + [kept].compactMap(\.self), kept?.timeline ?? taken)
        }

        // --- [HISTORY]

        private func keeping(_ step: SimulationStep, in slot: Int) -> Self {
            var timeline = self
            timeline.kept[slot] = step
            return timeline
        }

        private func slot(for step: SimulationStep) -> Int? {
            let held = kept.indexed().compactMap { slot, step in step.map { step in (slot: slot, time: step.time) } }.sorted { earlier, later in earlier.time < later.time }
            let times = held.map { entry in entry.time }
            let gaps = zip(chain([0.0], times), chain(times.dropFirst(), [step.time])).map { before, after in (after - before) / (step.time - before) }
            return kept.firstIndex(of: nil) ?? zip(held, gaps).min { one, other in one.1 < other.1 }?.0.slot
        }

        private func returned(to time: Double, by clock: SimulationClock) -> (Self, Int?) {
            let target = clock.tick(reaching: time)
            var timeline = self
            timeline.kept = kept.map { step in step.flatMap { step in clock.tick(of: step) <= target ? step : nil } }
            let nearest = timeline.kept.indexed().compactMap { slot, step in step.map { step in (slot: slot, step: step) } }.max { one, other in one.step.time < other.step.time }
            timeline.last = nearest?.step
            return (timeline, nearest?.slot)
        }
    }
}
