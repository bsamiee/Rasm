// --- [TYPES] ---------------------------------------------------------------------------

struct EffectClock: Equatable, Sendable {
    private var elapsed = 0.0
    private var resumed: Double?
    private var boundary = 0.0
    private var held: Double?
    private(set) var last: Double?

    var isRunning: Bool { resumed != nil }

    func time(at moment: @autoclosure () -> Double) -> Double {
        let running: Double = resumed.map { start in max(0, max(moment(), boundary) - start) } ?? 0
        return held ?? elapsed + running
    }

    func moment(of time: Double) -> Double? { resumed.map { start in start + time - elapsed } }

    func holding(_ time: Double?) -> Self { with { clock in clock.held = time } }

    func reaching(_ moment: Double) -> Self { with { clock in clock.boundary = max(boundary, moment) } }

    func running(_ isRunning: Bool, at moment: Double) -> Self {
        let now = max(moment, boundary)
        return with { clock in (clock.elapsed, clock.resumed) = (time(at: now), isRunning ? now : nil) }
    }

    func resting() -> Self { isRunning ? running(false, at: last ?? 0) : self }

    func showing(at moment: Double, isRunning: Bool) -> (clock: Self, step: Double) {
        let next = isRunning ? self.isRunning ? self : running(true, at: moment) : resting()
        return (next.with { clock in clock.last = moment }, isRunning && self.isRunning ? max(0, moment - (last ?? moment)) : 0)
    }

    private func with(_ change: (inout Self) -> Void) -> Self {
        var clock = self
        change(&clock)
        return clock
    }
}
