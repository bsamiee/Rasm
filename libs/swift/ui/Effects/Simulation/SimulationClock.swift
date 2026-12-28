internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SimulationClock: Hashable, Sendable {
    public var stepsPerSecond: Double = 60
    public var mostSteps: Int = 4
}

public struct SimulationStep: Equatable, Sendable {
    public let index: Int
    public let time: Double
    public let seconds: Double
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SimulationClock {
    internal var isValid: Bool { stepsPerSecond.isFinite && stepsPerSecond > 0 && mostSteps > 0 }

    private func tick(at time: Double) -> Double { (time * stepsPerSecond + 1e-6).rounded(.down) }

    internal func steps(after last: SimulationStep?, to time: Double) -> [SimulationStep] {
        let target = max(0, tick(at: time))
        let held = last.map { step in (index: step.index, tick: tick(at: step.time)) }.flatMap { held in held.tick <= target ? held : nil }
        let first = max(held?.tick ?? 0, target - Double(mostSteps))
        let start = held == nil ? [SimulationStep(index: 0, time: first / stepsPerSecond, seconds: 0)] : []
        let count = Int(exactly: target - first) ?? 0
        return start
            + (1..<(count + 1)).map { offset in
                SimulationStep(index: (held?.index ?? 0) + offset, time: (first + Double(offset)) / stepsPerSecond, seconds: 1 / stepsPerSecond)
            }
    }

    internal func next(after step: SimulationStep, since last: Double, before time: Double) -> Double? {
        let tick = tick(at: step.time) + 1
        let moment = tick / stepsPerSecond
        return moment > last && tick < self.tick(at: time) ? moment : nil
    }
}
