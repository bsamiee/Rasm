internal import CustomDump
internal import Testing

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Run {
    let clock: SimulationClock
    private var timeline: SimulationClock.Timeline
    private var copies: [Int: [Double]] = [:]
    private var shown: Double?
    private(set) var state: [Double] = []
    private(set) var taken = 0

    init(_ clock: SimulationClock = SimulationClock(), room: Int = 0) {
        self.clock = clock
        timeline = SimulationClock.Timeline(room: room)
    }

    var last: SimulationStep? { timeline.last }
    var owed: Double { timeline.owed(at: shown ?? 0, by: clock) }

    func place(at time: Double) -> Double { Double(timeline.last?.index ?? 0) - 1 + timeline.share(at: time, by: clock) }

    private func isBack(_ time: Double) -> Bool { shown.map { shown in time < shown } ?? false }

    private func following(to time: Double) -> Double? { timeline.next(before: time, by: clock, isBack: isBack(time)) ?? (shown == time ? nil : time) }

    mutating func show(_ time: Double) {
        let moves = timeline.moves(to: time, by: clock, back: isBack(time) ? time : nil, owing: owed)
        taken = 0
        moves.forEach { move, reached in
            switch move {
            case .restore(let slot): state = copies[slot, default: []]
            case .take(let step):
                state = step.index == 0 ? [step.time] : state + [step.time]
                taken += step.index == 0 ? 0 : 1
            case .keep(let slot): copies[slot] = state
            }
            timeline = reached
        }
        shown = time
    }

    mutating func render(_ time: Double) { while let moment = self.following(to: time) { self.show(moment) } }
}

private func steps(through count: Int) -> [Double] { (0...count).map { index in Double(index) / 60 } }

// --- [TESTS] ---------------------------------------------------------------------------

struct SimulationClockTests {

    // --- [FRAMES]

    @Test(arguments: [15, 24, 30, 50, 60, 90, 120, 144, 240]) func aMomentIsTheSameAtEveryFrameRate(_ rate: Int) {
        var run = Run()
        (0...(2 * rate)).forEach { frame in run.show(Double(frame) / Double(rate)) }
        expectNoDifference(run.state, steps(through: 120))
    }

    @Test func aFastDisplayMovesAsEvenlyAsTime() {
        var run = Run()
        let error = (0...240).map { frame -> Double in
            let time = Double(frame) / 144
            run.show(time)
            return abs(run.place(at: time) - 60 * time)
        }
        #expect(error.allSatisfy { error in error < 1e-5 })
    }

    @Test func timeThatStandsStillTakesNoStep() {
        var run = Run()
        run.show(1)
        (0..<40).forEach { _ in run.show(1) }
        expectNoDifference(run.taken, 0)
        expectNoDifference(run.owed, 0)
    }

    // --- [STALLS]

    @Test func aStalledViewCatchesUpAndLeavesNoStepOut() {
        var run = Run()
        let stalled = (0...60).map { frame in Double(frame) / 60 } + (0...60).map { frame in 2.5 + Double(frame) / 60 }
        let most = stalled.map { time -> Int in
            run.show(time)
            return run.taken
        }
        expectNoDifference(most.max(), 4)
        expectNoDifference(run.state, steps(through: 210))
    }

    @Test func aViewThatComesBackAfterAnHourGoesOnFromWhereItWas() {
        var run = Run()
        (0...60).forEach { frame in run.show(Double(frame) / 60) }
        (0...60).forEach { frame in run.show(3600 + Double(frame) / 60) }
        expectNoDifference(run.owed, 0)
        expectNoDifference(Array(run.state.prefix(61)), steps(through: 60))
        expectNoDifference(run.last?.index, 60 + 120 + 60)
    }

    @Test func aMachineTooSlowForItsBacklogLetsItGo() {
        var run = Run()
        var time = 0.0
        let owed = (0..<400).map { frame -> Double in
            time += frame == 60 ? 1 : max(1.0 / 60, 0.005 + 0.02 * Double(run.taken))
            run.show(time)
            return run.owed
        }
        #expect(owed.contains { steps in steps > 50 })
        #expect(owed.suffix(200).allSatisfy { steps in steps <= 4 })
    }

    // --- [SCRUBBING]

    @Test(arguments: [(2, 0), (6, 2), (60, 8), (600, 100), (3000, 600)]) func earlierStatesLieDenserTowardThePresent(_ back: Int, _ most: Int) {
        var run = Run(SimulationClock(mostSteps: 1 << 20, mostLag: .infinity), room: 32)
        (0...3600).forEach { frame in run.show(Double(frame) / 60) }
        run.show(Double(3600 - back) / 60)
        #expect(run.taken <= most)
        expectNoDifference(run.state, steps(through: 3600 - back))
    }

    @Test(arguments: [0, 1, 7, 32]) func anExactFrameIsReachedFromAnywhere(_ room: Int) {
        var run = Run(room: room)
        let wrong = [0, 0.5, 9, 3, 3.02, 2.99, 0.01, 7.5, 7.4, 2, 30, 1].filter { time in
            run.show(time)
            run.show(time + 0.3)
            run.render(time)
            return run.state != steps(through: Int((60 * time - 1e-6).rounded(.up)))
        }
        expectNoDifference(wrong, [])
    }

    @Test func aSolverItsReaderPulledAheadStandsUntilTheFramesReachIt() {
        let clock = SimulationClock(stepsPerSecond: 120)
        let ahead = SimulationClock.Timeline().reaching(SimulationStep(index: 4, time: 4.0 / 120, seconds: 1.0 / 120))
        #expect(ahead.moves(to: 2.2 / 120, by: clock).isEmpty)
        expectNoDifference(ahead.next(before: 2.2 / 120, by: clock, isBack: false), nil)
        expectNoDifference(ahead.moves(to: 2.2 / 120, by: clock, back: 2.2 / 120).first?.move, .take(SimulationStep(index: 0, time: 0, seconds: 0)))
    }

    @Test(arguments: [0, -1, .nan, .infinity]) func aClockWithoutARateIsRefused(_ rate: Double) { #expect(!SimulationClock(stepsPerSecond: rate).isValid) }
}
