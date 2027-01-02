internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Pointer
internal import TestSupport
internal import Testing

@testable internal import InputMapping

// --- [FIXTURES] ------------------------------------------------------------------------

extension Trigger {
    static let a = key(page: 7, usage: 4)
    static let b = key(page: 7, usage: 5)
    static let c = key(page: 7, usage: 6)
    static let h = key(page: 7, usage: 11)
    static let j = key(page: 7, usage: 13)
    static let k = key(page: 7, usage: 14)
    static let space = key(page: 7, usage: 44)
    static let capsLock = key(page: 7, usage: 57)
    static let leftControl = key(page: 7, usage: 224)
}

extension BindingTiming {
    static let scripted = BindingTiming(
        dragDistance: 20, stepPause: .milliseconds(100), longPress: .milliseconds(200), tapAlone: .milliseconds(300), chord: .milliseconds(50), doublePress: .milliseconds(250), debounce: .zero,
        delay: .milliseconds(200))
}

func input(
    _ trigger: Trigger, _ edge: PhysicalEvent.Edge, at milliseconds: Int, device: UUID? = nil, modifiers: CGEventFlags = [], delta: SIMD2<Double> = .zero, location: CGPoint? = nil
) -> PhysicalEvent { PhysicalEvent(trigger: trigger, edge: edge, timestamp: .milliseconds(milliseconds), device: device, modifiers: modifiers, delta: delta, location: location) }

func binding(_ trigger: Trigger, _ outputs: [TriggerBinding<String>.Output], condition: RuleCondition = .all([])) -> TriggerBinding<String> {
    TriggerBinding(trigger: trigger, condition: condition, outputs: outputs)
}

func output(_ phase: BindingPhase, _ action: String) -> TriggerBinding<String>.Output { TriggerBinding<String>.Output(phase: phase, action: action) }

struct Emission: Equatable, Sendable, CustomStringConvertible {
    let at: Int
    let action: String
    let edge: PhysicalEvent.Edge

    var description: String { "\(at) ms \(action) \(edge.rawValue)" }
}

enum Step: Sendable {
    case send(PhysicalEvent)
    case wait(Int)
    case interrupt(Int)
    case cancel(UUID?)
    case rules([TriggerBinding<String>])
}

struct Run {
    let answers: [PhysicalEvent.Route]
    let decisions: [InputRouter<String>.Decision]

    var emissions: [Emission] { decisions.flatMap { decision in decision.emissions.map { Emission(at: Int(decision.event.timestamp / .milliseconds(1)), action: $0.output.action, edge: $0.edge) } } }
    var replayed: [Trigger] { decisions.filter { $0.route == .replay }.map(\.event.trigger) }
}

extension InputRouter.Outcome where Action == String {
    var decisions: [InputRouter<String>.Decision] {
        switch self {
        case .decided(let decision, let prior, _): prior + [decision]
        case .scheduled(let decisions), .interrupted(_, let decisions): decisions
        }
    }
}

struct Script: Sendable {
    let clock: HeldClock
    let epoch: ContinuousClock.Instant
    let router: InputRouter<String>
    let timing: BindingTiming

    init(
        _ bindings: [TriggerBinding<String>], timing: BindingTiming = .scripted, options: InputRouter<String>.Options = .init(), clock: HeldClock? = nil,
        epoch: ContinuousClock.Instant = ContinuousClock().systemEpoch
    ) {
        self.clock = clock ?? HeldClock(now: epoch)
        self.epoch = epoch
        self.timing = timing
        router = InputRouter(options, clock: self.clock, epoch: epoch)
        router.rules = RuleSnapshot(rules: [MappingRule(name: "scripted", bindings: bindings)], timing: timing)
    }

    func run(_ steps: [Step]) -> Run {
        let results = steps.map { step in (answer: perform(step), decisions: observed()) }
        return Run(answers: results.compactMap(\.answer), decisions: results.flatMap(\.decisions))
    }

    func observed() -> [InputRouter<String>.Decision] { router.drain().flatMap(\.decisions) }

    private func move(to time: Duration) { clock.advance(by: time - epoch.duration(to: clock.now)) }

    private func perform(_ step: Step) -> PhysicalEvent.Route? {
        switch step {
        case .send(let event):
            move(to: event.timestamp)
            return router.route(event)
        case .wait(let milliseconds):
            move(to: .milliseconds(milliseconds))
            return nil
        case .interrupt(let milliseconds):
            move(to: .milliseconds(milliseconds))
            router.interrupt(at: .milliseconds(milliseconds))
            return nil
        case .cancel(let device):
            router.cancel(device: device)
            return nil
        case .rules(let bindings):
            router.rules = RuleSnapshot(rules: [MappingRule(name: "scripted", bindings: bindings)], timing: timing)
            return nil
        }
    }
}

private let modifierMatches: [(required: CGEventFlags, allowed: CGEventFlags?, held: CGEventFlags, actions: [String])] = [
    ([], [], .maskCommand, []), ([], nil, .maskCommand, ["a"]), (.maskShift, [], .maskShift, ["a"]), (.maskShift, [], [], []), ([], [], [], ["a"])
]

private let drawnPaths: [(points: [SIMD2<Double>], tolerance: Double, matches: Bool)] = [
    ([[10, 10], [60, 10], [60, 60]], 20, true), ([[100, 100], [100, 0], [0, 0]], 20, false), ([[0, 0], [100, 0], [100, 130]], 20, true), ([[0, 0], [100, 0], [0, 100]], 20, false),
    ([[0, 0], [100, 0], [100, 100]], 0, true), ([[0, 0], [100, 0], [100, 100]], -1, false), ([[0, 0], [100, 0], [100, 100]], .nan, false)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct PressTests {
    @Test(arguments: [
        (199, [Emission(at: 199, action: "tap", edge: .pulse)]), (200, [Emission(at: 200, action: "hold", edge: .down), Emission(at: 200, action: "hold", edge: .up)]),
        (350, [Emission(at: 200, action: "hold", edge: .down), Emission(at: 350, action: "hold", edge: .up)])
    ]) func aReleaseBeforeTheLongPressTapsAndOneAtItHolds(release: Int, emissions: [Emission]) {
        let run = Script([binding(.a, [output(.alone, "tap"), output(.held, "hold")])]).run([.send(input(.a, .down, at: 0)), .send(input(.a, .up, at: release))])
        expectNoDifference(run.emissions, emissions)
        expectNoDifference(run.answers, [.deferInput, .consume])
    }

    @Test func aQuietLongPressFiresWhenItsDeadlinePasses() {
        let run = Script([binding(.a, [output(.alone, "tap"), output(.held, "hold")])]).run([.send(input(.a, .down, at: 0)), .wait(199), .wait(200), .send(input(.a, .up, at: 260))])
        expectNoDifference(run.emissions, [Emission(at: 200, action: "hold", edge: .down), Emission(at: 260, action: "hold", edge: .up)])
    }

    @Test(arguments: [(299, [Emission(at: 299, action: "tap", edge: .pulse)]), (300, [])]) func aTapAloneEndsWithItsWindow(release: Int, emissions: [Emission]) {
        let run = Script([binding(.a, [output(.alone, "tap")])]).run([.send(input(.a, .down, at: 0)), .send(input(.a, .up, at: release))])
        expectNoDifference(run.emissions, emissions)
        expectNoDifference(run.answers, [.consume, .consume])
    }

    @Test func anotherKeyBetweenPressAndReleaseEndsTheTapAndReplaysTheKey() {
        let run = Script([binding(.a, [output(.alone, "tap"), output(.held, "hold")])]).run([
            .send(input(.a, .down, at: 0)), .send(input(.b, .down, at: 80)), .send(input(.a, .up, at: 150)), .send(input(.b, .up, at: 160))
        ])
        expectNoDifference(run.emissions, [])
        expectNoDifference(run.answers, [.deferInput, .pass, .replay, .pass])
    }

    @Test(arguments: [(95, [Emission(at: 150, action: "tap", edge: .pulse)], PhysicalEvent.Route.consume), (100, [], .replay), (105, [], .replay)])
    func anInterruptionReportedLateCountsFromItsOwnInstant(instant: Int, emissions: [Emission], release: PhysicalEvent.Route) {
        let run = Script([binding(.a, [output(.alone, "tap"), output(.held, "hold")])]).run([.send(input(.a, .down, at: 100)), .interrupt(instant), .send(input(.a, .up, at: 150))])
        expectNoDifference(run.emissions, emissions)
        expectNoDifference(run.answers, [.deferInput, release])
    }

    @Test func pressedHoldsUntilReleaseAndReleasedFollowsIt() {
        let run = Script([binding(.a, [output(.pressed, "press"), output(.released, "release")])]).run([.send(input(.a, .down, at: 0)), .send(input(.a, .up, at: 50))])
        expectNoDifference(run.emissions, [Emission(at: 0, action: "press", edge: .down), Emission(at: 50, action: "press", edge: .up), Emission(at: 50, action: "release", edge: .pulse)])
        expectNoDifference(run.answers, [.consume, .consume])
    }

    @Test(arguments: [
        (299, [Emission(at: 299, action: "double", edge: .down), Emission(at: 309, action: "double", edge: .up)], [PhysicalEvent.Route.pass, .pass, .consume, .consume]),
        (300, [], [.pass, .pass, .pass, .pass])
    ]) func aSecondPressInsideTheDoublePressWindowFires(second: Int, emissions: [Emission], answers: [PhysicalEvent.Route]) {
        let run = Script([binding(.a, [output(.doublePress, "double")])]).run([
            .send(input(.a, .down, at: 0)), .send(input(.a, .up, at: 50)), .send(input(.a, .down, at: second)), .send(input(.a, .up, at: second + 10))
        ])
        expectNoDifference(run.emissions, emissions)
        expectNoDifference(run.answers, answers)
    }

    @Test(arguments: [
        (49, [Emission(at: 0, action: "e", edge: .down), Emission(at: 10, action: "e", edge: .up)]),
        (50, [Emission(at: 0, action: "e", edge: .down), Emission(at: 10, action: "e", edge: .up), Emission(at: 50, action: "e", edge: .down), Emission(at: 60, action: "e", edge: .up)])
    ]) func aPressInsideTheDebounceWindowIsSwallowed(second: Int, emissions: [Emission]) {
        var timing = BindingTiming.scripted
        timing.debounce = .milliseconds(40)
        let run = Script([binding(.a, [output(.pressed, "e")])], timing: timing).run([
            .send(input(.a, .down, at: 0)), .send(input(.a, .up, at: 10)), .send(input(.a, .down, at: second)), .send(input(.a, .up, at: second + 10))
        ])
        expectNoDifference(run.emissions, emissions)
        expectNoDifference(run.answers, [.consume, .consume, .consume, .consume])
    }

    @Test func aTimedRepeatStartsAfterItsDelayAndIgnoresTheDevicesOwn() {
        var timing = BindingTiming.scripted
        (timing.repeatDelay, timing.repeatInterval) = (.milliseconds(400), .milliseconds(50))
        let run = Script([binding(.a, [TriggerBinding<String>.Output(action: "a", repeats: true)])], timing: timing).run([
            .send(input(.a, .down, at: 0)), .send(input(.a, .down, at: 250)), .wait(400), .wait(450), .wait(500), .send(input(.a, .up, at: 520))
        ])
        expectNoDifference(
            run.emissions,
            [
                Emission(at: 0, action: "a", edge: .down), Emission(at: 400, action: "a", edge: .pulse), Emission(at: 450, action: "a", edge: .pulse), Emission(at: 500, action: "a", edge: .pulse),
                Emission(at: 520, action: "a", edge: .up)
            ])
    }

    @Test func aRepeatFromTheDeviceFiresWhenNoIntervalIsSet() {
        let run = Script([binding(.a, [TriggerBinding<String>.Output(action: "a", repeats: true)])]).run([
            .send(input(.a, .down, at: 0)), .send(input(.a, .down, at: 250)), .send(input(.a, .up, at: 300))
        ])
        expectNoDifference(run.emissions, [Emission(at: 0, action: "a", edge: .down), Emission(at: 250, action: "a", edge: .pulse), Emission(at: 300, action: "a", edge: .up)])
    }

    @Test func aDelayedActionRunsAtItsDeadlineAfterTheRelease() {
        let run = Script([binding(.a, [output(.delayed, "late"), output(.cancelled, "stop")])]).run([.send(input(.a, .down, at: 0)), .send(input(.a, .up, at: 50)), .wait(199), .wait(200)])
        expectNoDifference(run.emissions, [Emission(at: 200, action: "late", edge: .pulse)])
    }

    @Test func anotherKeyBeforeTheDelayCancelsIt() {
        let run = Script([binding(.a, [output(.delayed, "late"), output(.cancelled, "stop")])]).run([.send(input(.a, .down, at: 0)), .send(input(.b, .down, at: 100)), .wait(200)])
        expectNoDifference(run.emissions, [Emission(at: 100, action: "stop", edge: .pulse)])
    }

    @Test func followedByFiresWhenAnotherKeyGoesDownDuringThePress() {
        let run = Script([binding(.a, [output(.followedBy, "next")])]).run([.send(input(.a, .down, at: 0)), .send(input(.b, .down, at: 50)), .send(input(.a, .up, at: 90))])
        expectNoDifference(run.emissions, [Emission(at: 50, action: "next", edge: .pulse)])
    }

    @Test(arguments: [
        (
            [Step.send(input(.a, .down, at: 0)), .send(input(.b, .down, at: 50)), .send(input(.b, .up, at: 60)), .send(input(.a, .up, at: 100))],
            [Emission(at: 50, action: "modifier", edge: .down), Emission(at: 100, action: "modifier", edge: .up)]
        ), ([.send(input(.a, .down, at: 0)), .send(input(.a, .up, at: 100))], [])
    ]) func aLazyOutputWaitsForAnotherKey(steps: [Step], emissions: [Emission]) {
        expectNoDifference(Script([binding(.a, [TriggerBinding<String>.Output(action: "modifier", lazy: true)])]).run(steps).emissions, emissions)
    }

    @Test func haltLetsItsListFinishAndEndsTheListsAfterIt() {
        let halting = Script([binding(.a, [TriggerBinding<String>.Output(action: "one", halt: true), output(.pressed, "two"), output(.alone, "tap"), output(.released, "after")])])
        let run = halting.run([.send(input(.a, .down, at: 0)), .send(input(.a, .up, at: 20))])
        expectNoDifference(run.emissions, [Emission(at: 0, action: "one", edge: .pulse), Emission(at: 0, action: "two", edge: .down), Emission(at: 20, action: "two", edge: .up)])
    }

    @Test func aConditionSelectsAnOutput() {
        let conditional = Script([binding(.a, [TriggerBinding<String>.Output(action: "in editor", condition: .application("editor")), output(.pressed, "always")])])
        let outside = conditional.run([.send(input(.a, .down, at: 0)), .send(input(.a, .up, at: 10))])
        conditional.router.context = RuleContext(application: "editor")
        let inside = conditional.run([.send(input(.a, .down, at: 20))])
        expectNoDifference(outside.emissions.map(\.action), ["always", "always"])
        expectNoDifference(inside.emissions.map(\.action), ["in editor", "always"])
    }
}

struct ChordTests {
    private static let chord = Trigger.chord([.j, .k])

    @Test func bothMembersInsideTheWindowFireTheChordAndTheFirstReleaseEndsIt() {
        let run = Script([binding(Self.chord, [output(.pressed, "chord")])]).run([
            .send(input(.j, .down, at: 0)), .send(input(.k, .down, at: 30)), .send(input(.j, .up, at: 100)), .send(input(.k, .up, at: 150))
        ])
        expectNoDifference(run.emissions, [Emission(at: 30, action: "chord", edge: .down), Emission(at: 100, action: "chord", edge: .up)])
        expectNoDifference(run.answers, [.deferInput, .consume, .consume, .consume])
        expectNoDifference(run.replayed, [])
    }

    @Test(arguments: [(49, ["chord"], [Trigger]()), (50, ["chord"], []), (51, [], [.j])]) func theSecondMemberCanArriveAtTheDeadline(second: Int, actions: [String], replayed: [Trigger]) {
        let run = Script([binding(Self.chord, [output(.pressed, "chord")])]).run([.send(input(.j, .down, at: 0)), .send(input(.k, .down, at: second))])
        expectNoDifference(run.emissions.map(\.action), actions)
        expectNoDifference(run.replayed, replayed)
    }

    @Test func aLoneMemberIsReplayedWhenTheWindowEnds() {
        let run = Script([binding(Self.chord, [output(.pressed, "chord")])]).run([.send(input(.j, .down, at: 0)), .wait(49), .wait(50), .send(input(.j, .up, at: 80))])
        expectNoDifference(run.emissions, [])
        expectNoDifference(run.replayed, [.j])
        expectNoDifference(run.answers, [.deferInput, .pass])
    }

    @Test(arguments: [(ChordOptions.Order.forward, [Trigger.j, .k], ["chord"]), (.forward, [.k, .j], []), (.reverse, [.k, .j], ["chord"]), (.reverse, [.j, .k], []), (.any, [.k, .j], ["chord"])])
    func pressOrderDecidesWhichArrivalsFormTheChord(order: ChordOptions.Order, presses: [Trigger], actions: [String]) {
        let row = TriggerBinding(trigger: Self.chord, outputs: [output(.pressed, "chord")], chordOptions: ChordOptions(pressOrder: order))
        let run = Script([row]).run(presses.enumerated().map { offset, key in .send(input(key, .down, at: offset * 30)) })
        expectNoDifference(run.emissions.map(\.action), actions)
    }

    @Test(arguments: [(ChordOptions.Release.first, 100), (.last, 150)]) func endsOnDecidesWhichReleaseEndsTheChord(release: ChordOptions.Release, end: Int) {
        let row = TriggerBinding(trigger: Self.chord, outputs: [output(.pressed, "chord")], chordOptions: ChordOptions(endsOn: release))
        let run = Script([row]).run([.send(input(.j, .down, at: 0)), .send(input(.k, .down, at: 30)), .send(input(.j, .up, at: 100)), .send(input(.k, .up, at: 150))])
        expectNoDifference(run.emissions, [Emission(at: 30, action: "chord", edge: .down), Emission(at: end, action: "chord", edge: .up)])
    }

    @Test(arguments: [Trigger.j, .k]) func releaseOrderExpiresWithTheChordWindow(first: Trigger) {
        let row = TriggerBinding(trigger: Self.chord, outputs: [output(.pressed, "chord")], chordOptions: ChordOptions(releaseOrder: .forward))
        let run = Script([row]).run([.send(input(.j, .down, at: 0)), .send(input(.k, .down, at: 30)), .send(input(first, .up, at: 100))])
        expectNoDifference(run.emissions, [Emission(at: 0, action: "chord", edge: .down), Emission(at: 100, action: "chord", edge: .up)])
    }

    @Test(arguments: [(false, [String]()), (true, ["chord"])]) func anUnrelatedKeyBreaksTheChordUnlessInterruptionIsAllowed(allowed: Bool, actions: [String]) {
        let row = TriggerBinding(trigger: Self.chord, outputs: [output(.pressed, "chord")], chordOptions: ChordOptions(allowsInterruption: allowed))
        let run = Script([row]).run([.send(input(.j, .down, at: 0)), .send(input(.a, .down, at: 20)), .send(input(.k, .down, at: 35))])
        expectNoDifference(run.emissions.map(\.action), actions)
        expectNoDifference(run.replayed, allowed ? [.a] : [.j])
    }
}

struct SequenceTests {
    private static let bindings = [binding(.sequence([.a, .b]), [output(.pressed, "sequence")])]

    @Test(arguments: [(249, [Emission(at: 249, action: "sequence", edge: .down), Emission(at: 259, action: "sequence", edge: .up)]), (250, [])]) func theNextStepMustArriveInsideTheGap(
        second: Int, emissions: [Emission]
    ) {
        let run = Script(Self.bindings).run([.send(input(.a, .down, at: 0)), .send(input(.a, .up, at: 20)), .send(input(.b, .down, at: second)), .send(input(.b, .up, at: second + 10))])
        expectNoDifference(run.emissions, emissions)
        expectNoDifference(run.answers.first, .pass)
    }

    @Test func anotherKeyBetweenStepsEndsTheSequence() {
        let run = Script(Self.bindings).run([
            .send(input(.a, .down, at: 0)), .send(input(.a, .up, at: 20)), .send(input(.c, .down, at: 100)), .send(input(.c, .up, at: 110)), .send(input(.b, .down, at: 200))
        ])
        expectNoDifference(run.emissions, [])
        expectNoDifference(run.answers, [.pass, .pass, .pass, .pass, .pass])
    }

    @Test func aSequenceGapOfItsOwnReplacesTheDoublePressInterval() {
        var timing = BindingTiming.scripted
        timing.sequence = .milliseconds(100)
        let run = Script(Self.bindings, timing: timing).run([.send(input(.a, .down, at: 0)), .send(input(.a, .up, at: 20)), .send(input(.b, .down, at: 100))])
        expectNoDifference(run.emissions, [])
    }
}

struct MotionTests {
    private static let drag = [binding(.button(.center), [output(.right, "right"), output(.left, "left")])]

    @Test func aDragStepsOncePerDistanceAndWaitsOutItsPause() {
        let run = Script(Self.drag).run([
            .send(input(.button(.center), .down, at: 0)), .send(input(.movement, .change, at: 10, delta: [12, 0])), .send(input(.movement, .change, at: 30, delta: [10, 0])),
            .send(input(.movement, .change, at: 60, delta: [-25, 0])), .send(input(.movement, .change, at: 140, delta: [-25, 0])), .send(input(.button(.center), .up, at: 300))
        ])
        expectNoDifference(run.emissions, [Emission(at: 30, action: "right", edge: .pulse), Emission(at: 140, action: "left", edge: .pulse)])
        expectNoDifference(run.answers, [.deferInput, .deferInput, .consume, .consume, .consume, .consume])
    }

    @Test(arguments: [(19.0, [String]()), (20.0, ["right"])]) func aDragMustCoverTheDragDistance(distance: Double, actions: [String]) {
        let run = Script(Self.drag).run([.send(input(.button(.center), .down, at: 0)), .send(input(.movement, .change, at: 10, delta: [distance, 0]))])
        expectNoDifference(run.emissions.map(\.action), actions)
    }

    @Test func aWheelStepsOncePerPause() {
        let run = Script([binding(.wheel(.vertical), [output(.down, "down"), output(.up, "up")])]).run([
            .send(input(.wheel(.vertical), .change, at: 0, delta: [0, 1])), .send(input(.wheel(.vertical), .change, at: 50, delta: [0, 1])),
            .send(input(.wheel(.vertical), .change, at: 100, delta: [0, -1]))
        ])
        expectNoDifference(run.emissions, [Emission(at: 0, action: "down", edge: .pulse), Emission(at: 100, action: "up", edge: .pulse)])
        expectNoDifference(run.answers, [.consume, .consume, .consume])
    }

    @Test func motionNoRuleReadsPassesWithoutAnOutcome() {
        let script = Script([binding(.a, [output(.pressed, "a")])])
        let silent = script.run([.send(input(.movement, .change, at: 0, delta: [4, 0]))])
        script.router.reportsUnmatched = true
        let reported = script.run([.send(input(.movement, .change, at: 10, delta: [4, 0])), .send(input(.movement, .change, at: 20, delta: [4, 0]))])
        let burst = [30, 31, 32].map { script.router.route(input(.movement, .change, at: $0, delta: [4, 0])) }
        expectNoDifference(silent.answers, [.pass])
        expectNoDifference(silent.decisions.count, 0)
        expectNoDifference(reported.decisions.map(\.route), [.pass, .pass])
        expectNoDifference(burst, [.pass, .pass, .pass])
        expectNoDifference(script.observed().map(\.event.timestamp), [.milliseconds(32)])
    }
}

struct StrokeTests {
    private static let bindings = [binding(.stroke([[0, 0], [100, 0], [100, 100]]), [output(.pressed, "corner")])]

    private static func drawn(_ points: [CGPoint]) -> [Step] {
        let moves = points.dropFirst().enumerated().map { offset, point in Step.send(input(.movement, .change, at: 10 + offset * 10, location: point)) }
        let first = points.first.map { [Step.send(input(.button(.right), .down, at: 0, location: $0))] } ?? []
        return first + moves + [.send(input(.button(.right), .up, at: 100, location: points.last))]
    }

    @Test(arguments: [
        ([CGPoint(x: 10, y: 10), CGPoint(x: 60, y: 10), CGPoint(x: 60, y: 60)], ["corner"]), ([CGPoint(x: 60, y: 60), CGPoint(x: 60, y: 10), CGPoint(x: 10, y: 10)], []),
        ([CGPoint(x: 10, y: 10), CGPoint(x: 15, y: 10), CGPoint(x: 15, y: 14)], [])
    ]) func aPathDrawnWithAPassingButtonMatchesItsShapeAtAnyScale(points: [CGPoint], actions: [String]) {
        let run = Script(Self.bindings).run(Self.drawn(points))
        expectNoDifference(run.emissions.map(\.action), actions)
        expectNoDifference(run.answers.filter { $0 != .pass }, [])
    }
}

struct ContextTests {
    @Test func anAssignmentTakesEffectForTheNextEvent() {
        let assignments: [String: (name: String, value: VariableValue)] = ["layer on": (name: "layer", value: 1), "layer off": (name: "layer", value: 0)]
        var options = InputRouter<String>.Options()
        options.projection = { assignments[$0].map { .assignment(VariableAssignment(name: $0.name, down: .set($0.value))) } ?? .effect }
        let bindings = [binding(.space, [output(.pressed, "layer on"), output(.released, "layer off")]), binding(.h, [output(.pressed, "left")], condition: .variable("layer", 1))]
        let run = Script(bindings, options: options).run([
            .send(input(.h, .down, at: 0)), .send(input(.h, .up, at: 10)), .send(input(.space, .down, at: 20)), .send(input(.h, .down, at: 30)), .send(input(.h, .up, at: 40)),
            .send(input(.space, .up, at: 50)), .send(input(.h, .down, at: 60)), .send(input(.h, .up, at: 70))
        ])
        expectNoDifference(
            run.emissions,
            [
                Emission(at: 20, action: "layer on", edge: .down), Emission(at: 30, action: "left", edge: .down), Emission(at: 40, action: "left", edge: .up),
                Emission(at: 50, action: "layer on", edge: .up), Emission(at: 50, action: "layer off", edge: .pulse)
            ])
        expectNoDifference(run.answers, [.pass, .pass, .consume, .consume, .consume, .consume, .pass, .pass])
    }

    @Test func aHeldButtonAndRestingFingersJoinTheContext() {
        let bindings = [binding(.h, [output(.pressed, "with button")], condition: .button(.right)), binding(.gesture(.tap, fingers: 1), [output(.pressed, "with rest")], condition: .fingers(2))]
        let run = Script(bindings).run([
            .send(input(.h, .down, at: 0)), .send(input(.h, .up, at: 5)), .send(input(.button(.right), .down, at: 10)), .send(input(.h, .down, at: 20)), .send(input(.h, .up, at: 30)),
            .send(input(.button(.right), .up, at: 40)), .send(input(.gesture(.tap, fingers: 1), .pulse, at: 50)), .send(input(.gesture(.rest, fingers: 2), .down, at: 60)),
            .send(input(.gesture(.tap, fingers: 1), .pulse, at: 70)), .send(input(.gesture(.rest, fingers: 2), .up, at: 80)), .send(input(.gesture(.tap, fingers: 1), .pulse, at: 90))
        ])
        expectNoDifference(
            run.emissions, [Emission(at: 20, action: "with button", edge: .down), Emission(at: 30, action: "with button", edge: .up), Emission(at: 70, action: "with rest", edge: .pulse)])
    }

    @Test(arguments: [
        (RuleCondition.all([]), true), (.any([]), false), (.not(.any([])), true), (.application("editor"), true), (.application("browser"), false), (.window("inbox"), true), (.window("Sent"), false),
        (.hour(9...17), true), (.hour(10...17), false), (.hour(0...8), false), (.variable("layer", 2), true), (.variable("absent", 0), true), (.variable("absent", 1), false),
        (.all([.application("editor"), .hour(9...9)]), true), (.all([.application("editor"), .hour(8...8)]), false), (.any([.application("browser"), .hour(9...9)]), true),
        (.not(.application("editor")), false)
    ]) func aConditionReadsItsContext(condition: RuleCondition, holds: Bool) {
        let context = RuleContext(application: "editor", window: "Inbox — Mail", hour: 9, variables: ["layer": 2])
        #expect(condition.matches(context) == holds)
    }

    @Test(arguments: [
        ([TriggerBinding<String>]([binding(.leftControl, [output(.pressed, "chorded")], condition: .changed)]), Trigger.capsLock, ["chorded"]), ([], .capsLock, ["control"]),
        ([binding(.leftControl, [output(.pressed, "chorded")], condition: .changed)], .leftControl, [])
    ]) func aSubstitutionRenamesItsKeyForTheRulesAfterIt(rules: [TriggerBinding<String>], key: Trigger, actions: [String]) {
        var options = InputRouter<String>.Options()
        options.projection = { $0 == "control" ? .event(.leftControl) : .effect }
        let substitution = TriggerBinding(trigger: .capsLock, stage: .simpleModifications, outputs: [output(.pressed, "control")])
        let run = Script([substitution] + rules, options: options).run([.send(input(key, .down, at: 0))])
        expectNoDifference(run.emissions.map(\.action), actions)
    }

    @Test(arguments: modifierMatches) func requiredModifiersMustBeHeldAndOthersMustBeAllowed(required: CGEventFlags, allowed: CGEventFlags?, held: CGEventFlags, actions: [String]) {
        let row = TriggerBinding(trigger: .a, required: required, allowed: allowed, outputs: [output(.pressed, "a")])
        expectNoDifference(Script([row]).run([.send(input(.a, .down, at: 0, modifiers: held))]).emissions.map(\.action), actions)
    }

    @Test func theFirstRowWinsWithinAStageAndRulesRunBeforeFunctionKeys() {
        let ordered = Script([binding(.a, [output(.pressed, "first")]), binding(.a, [output(.pressed, "second")])]).run([.send(input(.a, .down, at: 0))])
        let rows = [TriggerBinding(trigger: .a, stage: .functionKeys, outputs: [output(.pressed, "function")]), binding(.a, [output(.pressed, "rule")])]
        let staged = Script(rows).run([.send(input(.a, .down, at: 0))])
        expectNoDifference(ordered.emissions.map(\.action), ["first"])
        expectNoDifference(staged.emissions.map(\.action), ["rule"])
    }

    @Test func aSubstitutionOfOneDevicePrecedesTheOneForEveryDevice() {
        let device = UUID()
        let shared = TriggerBinding(trigger: .a, stage: .simpleModifications, outputs: [output(.pressed, "every device")])
        let scoped = TriggerBinding(trigger: .a, stage: .simpleModifications, condition: .device(device), outputs: [output(.pressed, "one device")])
        let run = Script([shared, scoped]).run([.send(input(.a, .down, at: 0, device: device)), .send(input(.a, .down, at: 10, device: UUID()))])
        expectNoDifference(run.emissions.map(\.action), ["one device", "every device"])
    }

    @Test(arguments: [(BindingDisposition.consume, PhysicalEvent.Route.consume), (.pass, .pass)]) func aRowWithoutActionsAnswersWithItsDisposition(
        disposition: BindingDisposition, answer: PhysicalEvent.Route
    ) {
        let run = Script([TriggerBinding<String>(trigger: .a, disposition: disposition)]).run([.send(input(.a, .down, at: 0)), .send(input(.a, .up, at: 10))])
        expectNoDifference(run.answers, [answer, answer])
        expectNoDifference(run.emissions, [])
    }
}

struct PairingTests {
    @Test func aReleaseTakesTheRouteOfItsPressAfterTheRulesChange() {
        let held = Script([binding(.a, [output(.pressed, "a")])]).run([.send(input(.a, .down, at: 0)), .rules([]), .send(input(.a, .up, at: 50))])
        let passed = Script([]).run([.send(input(.a, .down, at: 0)), .rules([binding(.a, [output(.pressed, "a")])]), .send(input(.a, .up, at: 50))])
        expectNoDifference(held.emissions, [Emission(at: 0, action: "a", edge: .down), Emission(at: 50, action: "a", edge: .up)])
        expectNoDifference(held.answers, [.consume, .consume])
        expectNoDifference(passed.emissions, [])
        expectNoDifference(passed.answers, [.pass, .pass])
    }

    @Test func cancellingADeviceReleasesItsPressesAndLeavesTheOthers() {
        let (first, second) = (UUID(), UUID())
        let run = Script([binding(.a, [output(.pressed, "a")]), binding(.b, [output(.pressed, "b")])]).run([
            .send(input(.a, .down, at: 0, device: first)), .send(input(.b, .down, at: 10, device: second)), .cancel(first), .send(input(.b, .up, at: 30, device: second)),
            .send(input(.a, .up, at: 40, device: first))
        ])
        expectNoDifference(
            run.emissions,
            [Emission(at: 0, action: "a", edge: .down), Emission(at: 10, action: "b", edge: .down), Emission(at: 0, action: "a", edge: .cancel), Emission(at: 30, action: "b", edge: .up)])
        expectNoDifference(run.answers, [.consume, .consume, .consume, .pass])
    }
}

struct OutcomeTests {
    @Test func aDeadlineWakesTheReaderAtItsInstant() async {
        let (sleeps, sleeping) = AsyncStream<Duration>.makeStream()
        let (releases, release) = AsyncStream<Void>.makeStream()
        let epoch = ContinuousClock().systemEpoch
        let clock = HeldClock(now: epoch) { remaining in
            sleeping.yield(remaining)
            _ = await releases.first { _ in true }
        }
        let script = Script([binding(.a, [output(.held, "hold")])], clock: clock, epoch: epoch)
        let answer = script.router.route(input(.a, .down, at: 0))
        let reader = Task {
            var outcomes = script.router.outcomes.makeAsyncIterator()
            let first = await outcomes.next(isolation: nil)
            let second = await outcomes.next(isolation: nil)
            return Run(answers: [], decisions: [first, second].compactMap(\.self).flatMap(\.decisions)).emissions
        }
        let asked = await sleeps.first { _ in true }
        release.yield()
        let emissions = await reader.value
        #expect(answer == .deferInput)
        #expect(asked == .milliseconds(200))
        expectNoDifference(emissions, [Emission(at: 200, action: "hold", edge: .down)])
    }

    @Test func recordingTakesTheNextPressWithTheRowThatWouldAnswerIt() async throws {
        let row = binding(.a, [output(.pressed, "a")])
        let script = Script([row])
        async let recorded = script.router.record()
        var outcomes = script.router.outcomes.makeAsyncIterator()
        let started = await outcomes.next(isolation: nil)
        let answers = [script.router.route(input(.a, .down, at: 10)), script.router.route(input(.a, .up, at: 20)), script.router.route(input(.a, .down, at: 30))]
        let recording = try await recorded
        let interrupted =
            switch started {
            case .interrupted?: true
            default: false
            }
        #expect(interrupted)
        #expect(recording.event.trigger == .a)
        #expect(recording.winner == row.id)
        expectNoDifference(answers, [.consume, .consume, .consume])
        expectNoDifference(script.observed().flatMap(\.emissions).map(\.output.action), ["a"])
    }

    @Test func aClickInsideTheStopAreaPassesWhileRecording() async throws {
        let script = Script([])
        async let recorded = script.router.record(stoppingIn: CGRect(x: 0, y: 0, width: 10, height: 10))
        var outcomes = script.router.outcomes.makeAsyncIterator()
        _ = await outcomes.next(isolation: nil)
        let inside = script.router.route(input(.button(.left), .down, at: 10, location: CGPoint(x: 5, y: 5)))
        let key = script.router.route(input(.b, .down, at: 20))
        let recording = try await recorded
        #expect(inside == .pass)
        #expect(key == .consume)
        #expect(recording.event.trigger == .b)
    }

    @Test func cancellingEveryDeviceEndsARecording() async {
        let script = Script([])
        let recorder = Task { await Result { () async throws(CancellationError) in try await script.router.record() } }
        var outcomes = script.router.outcomes.makeAsyncIterator()
        _ = await outcomes.next(isolation: nil)
        script.router.cancel()
        let outcome = await recorder.value
        #expect(throws: CancellationError.self) { try outcome.get() }
        #expect(script.router.isRecording(input(.a, .down, at: 0)) == false)
    }
}

struct PointerPathTests {
    private static let corner: [SIMD2<Double>] = [[0, 0], [100, 0], [100, 100]]

    @Test(arguments: drawnPaths) func aPathMatchesItsShapeWithinTheToleranceAndInItsDirection(points: [SIMD2<Double>], tolerance: Double, matches: Bool) throws {
        let template = try #require(PointerPath(Self.corner))
        let drawn = try #require(PointerPath(points))
        #expect(template.matches(drawn, tolerance: tolerance) == matches)
    }

    @Test(arguments: [[SIMD2<Double>](), [[5, 5]], [[5, 5], [5, 5]], [[0, 0], [.nan, 10]], [[0, 0], [.infinity, 0]]]) func aPathWithoutLengthIsNoPath(points: [SIMD2<Double>]) {
        #expect(PointerPath(points) == nil)
    }

    @Test func aDrawingJoinsStraightRunsAndKeepsCorners() {
        let start = input(.button(.right), .down, at: 0, location: .zero)
        let locations: [CGPoint?] = [CGPoint(x: 10, y: 0), nil, CGPoint(x: 10, y: 0), CGPoint(x: 30, y: 0), CGPoint(x: 30, y: 20), CGPoint(x: 20, y: 20)]
        let drawing = locations.reduce(PointerPath.Drawing(start, at: .zero, in: RuleContext())) { drawing, location in
            var next = drawing
            next.extend(to: location)
            return next
        }
        expectNoDifference(drawing.points, [[0, 0], [30, 0], [30, 20], [20, 20]])
        expectNoDifference(drawing.stroke(at: .milliseconds(9), distance: 30)?.trigger, .stroke([[0, 0], [30, 0], [30, 20], [20, 20]]))
        expectNoDifference(drawing.stroke(at: .milliseconds(9), distance: 40)?.trigger, nil)
    }
}
