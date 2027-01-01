internal import Containers

// --- [TYPES] ---------------------------------------------------------------------------

struct EffectClock: Editable, Equatable, Sendable {
    private var elapsed = 0.0
    private var resumed: Double?
    private var held: Double?
    private(set) var last: Double?

    var isRunning: Bool { held == nil && resumed != nil }

    static func periods(through time: Double, at rate: Double) -> Double {
        let nearest = (time * rate).rounded()
        return rate > 0 && nearest / rate > time ? nearest - 1 : nearest
    }

    static func periods(through time: Double, every duration: Double) -> Double {
        let nearest = (time / duration).rounded()
        return nearest * duration > time ? nearest - 1 : nearest
    }

    func time(at moment: @autoclosure () -> Double) -> Double { held ?? elapsed + (resumed.map { start in max(0, moment() - start) } ?? 0) }

    func moment(of time: Double) -> Double? {
        held == nil
            ? resumed.map { start in
                let moment = start + (time - elapsed)
                return self.time(at: moment) < time ? moment.nextUp : moment
            } : nil
    }

    func holding(_ time: Double?) -> Self { with { clock in clock.held = time } }
    func resting() -> Self { isRunning ? running(false, at: last ?? 0) : self }

    func running(_ isRunning: Bool, at moment: Double) -> Self { with { clock in (clock.elapsed, clock.resumed) = (time(at: moment), isRunning ? moment : nil) } }

    func showing(at moment: Double, isRunning: Bool) -> (clock: Self, step: Double) {
        let runs = isRunning && held == nil
        let next = runs == self.isRunning ? self : runs ? running(true, at: moment) : resting()
        return (next.with { $0.last = moment }, runs && self.isRunning ? max(0, moment - (last ?? moment)) : 0)
    }
}
