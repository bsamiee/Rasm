internal import AppKit
internal import CustomDump
internal import Pointer
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Step: Sendable {
    let timing: WheelEvent.Timing
    var offered: String? = "other"
    var owner: String?
    var capture: WheelCapture<String>?
    var starts = false
    var priorOwners: [String?] = []

    static func start(_ phase: NSEvent.Phase, at time: Double, owner: String, replacing prior: String? = nil) -> Self {
        Self(timing: .direct(phase, at: time), offered: owner, owner: owner, capture: held(owner, .gesture, at: time), starts: true, priorOwners: [prior])
    }

    static func change(at time: Double, owner: String) -> Self { Self(timing: .direct(.changed, at: time), owner: owner, capture: held(owner, .gesture, at: time)) }
    static func lift(at time: Double, owner: String) -> Self { Self(timing: .direct(.ended, at: time), owner: owner, capture: held(owner, .handoff, at: time)) }

    static func momentum(_ phase: NSEvent.Phase, at time: Double, owner: String?) -> Self {
        Self(timing: .momentum(phase, at: time), owner: owner, capture: owner.map { owner in held(owner, .momentum, at: time) })
    }
}

private struct Gesture: CustomTestStringConvertible, Sendable {
    let testDescription: String
    var policy = WheelRoutingPolicy(momentumHandoff: .milliseconds(100))
    let steps: [Step]
}

extension WheelEvent.Timing {
    fileprivate static func direct(_ phase: NSEvent.Phase, at time: Double) -> Self { Self(direct: phase, timestamp: .milliseconds(time)) }
    fileprivate static func momentum(_ phase: NSEvent.Phase, at time: Double) -> Self { Self(direct: [], timestamp: .milliseconds(time), momentum: phase) }
}

private func held(_ owner: String, _ phase: WheelEvent.CapturePhase, at time: Double) -> WheelCapture<String> { WheelCapture(owner: owner, phase: phase, timestamp: .milliseconds(time)) }

private let begin = Step.start(.began, at: 1_000, owner: "list")
private let end = Step.lift(at: 1_040, owner: "list")
private let handoff: [Step] = [.start(.began, at: 950, owner: "list"), .lift(at: 1_000, owner: "list")]

private let gestures: [Gesture] = [
    Gesture(
        testDescription: "a wheel notch over the map leaves the list in charge through the final momentum packet",
        steps: [
            .start(.began, at: 950, owner: "list"), Step(timing: .direct([], at: 960), offered: "map", owner: "map", capture: held("list", .gesture, at: 950), starts: true, priorOwners: [nil]),
            .change(at: 980, owner: "list"), .lift(at: 1_000, owner: "list"), .momentum(.began, at: 1_100, owner: "list"), Step(timing: .momentum(.ended, at: 1_200), owner: "list")
        ]),
    Gesture(
        testDescription: "momentum inside the handoff stays with the owner of the gesture until it ends",
        steps: [
            begin, .change(at: 1_020, owner: "list"), end, .momentum(.began, at: 1_130, owner: "list"), .momentum(.changed, at: 1_500, owner: "list"),
            Step(timing: .momentum(.ended, at: 1_600), owner: "list"), .momentum(.changed, at: 1_610, owner: nil)
        ]), Gesture(testDescription: "momentum at the handoff deadline stays with the list", steps: handoff + [.momentum(.began, at: 1_100, owner: "list")]),
    Gesture(testDescription: "momentum one nanosecond past the deadline has no owner", steps: handoff + [.momentum(.began, at: 1_100.000_001, owner: nil)]),
    Gesture(
        testDescription: "a negative handoff still admits momentum at the lift", policy: WheelRoutingPolicy(momentumHandoff: .milliseconds(-5)),
        steps: handoff + [.momentum(.began, at: 1_000, owner: "list")]),
    Gesture(testDescription: "a second gesture before momentum replaces the owner", steps: [begin, end, .start(.began, at: 1_080, owner: "map", replacing: "list"), .change(at: 1_100, owner: "map")]),
    Gesture(
        testDescription: "a declined replacement clears the owner it asked about",
        steps: [begin, Step(timing: .direct(.began, at: 1_080), offered: nil, priorOwners: ["list"]), Step(timing: .direct(.ended, at: 1_100))]),
    Gesture(testDescription: "a cancelled gesture hands nothing to momentum", steps: [begin, Step(timing: .direct(.cancelled, at: 1_020), owner: "list"), .momentum(.began, at: 1_030, owner: nil)]),
    Gesture(
        testDescription: "an orphan change starts a gesture that a stationary contact alone does not",
        steps: [Step(timing: .direct(.stationary, at: 990)), .start([.stationary, .changed], at: 1_000, owner: "list"), .change(at: 1_020, owner: "list")]),
    Gesture(
        testDescription: "a policy refusing orphans leaves that change unowned", policy: WheelRoutingPolicy(admitsOrphanChange: false),
        steps: [Step(timing: .direct(.changed, at: 1_000)), .start(.began, at: 1_020, owner: "list")]),
    Gesture(
        testDescription: "a wheel notch during a gesture takes its own target and leaves the gesture alone",
        steps: [
            begin, Step(timing: .direct([], at: 1_010), offered: nil, capture: begin.capture, priorOwners: [nil]),
            Step(timing: .direct([], at: 1_020), offered: "map", owner: "map", capture: begin.capture, starts: true, priorOwners: [nil]), .change(at: 1_040, owner: "list")
        ]),
    Gesture(
        testDescription: "preview and out-of-order events move nothing",
        steps: [Step(timing: .direct(.mayBegin, at: 900)), begin, Step(timing: .direct(.changed, at: 500), capture: begin.capture), .change(at: 1_020, owner: "list")]),
    Gesture(
        testDescription: "a new gesture starts although the last one was stamped later than now",
        steps: [
            .start(.began, at: 900_000, owner: "list"), Step(timing: .direct(.changed, at: 1_000), capture: held("list", .gesture, at: 900_000)),
            .start(.began, at: 1_020, owner: "map", replacing: "list"), .change(at: 1_040, owner: "map")
        ])
]

// --- [TESTS] ---------------------------------------------------------------------------

struct WheelRoutingTests {
    @Test(arguments: gestures) fileprivate func eachEventReachesTheOwnerOfItsGesture(_ gesture: Gesture) {
        var capture: WheelCapture<String>?
        let deliveries = gesture.steps.map { step -> (routed: (capture: WheelCapture<String>?, owner: String?, startsSequence: Bool), priorOwners: [String?]) in
            var priorOwners: [String?] = []
            let routed = step.timing.route(capture, policy: gesture.policy) { prior in
                priorOwners.append(prior)
                return step.offered
            }
            capture = routed.capture
            return (routed: routed, priorOwners: priorOwners)
        }
        expectNoDifference(deliveries.map(\.routed.capture), gesture.steps.map(\.capture))
        expectNoDifference(deliveries.map(\.routed.owner), gesture.steps.map(\.owner))
        expectNoDifference(deliveries.map(\.routed.startsSequence), gesture.steps.map(\.starts))
        expectNoDifference(deliveries.map(\.priorOwners), gesture.steps.map(\.priorOwners))
    }

    @Test func anAcceptedOwnerWithoutAPositionKeepsItsGesture() {
        let begun = WheelEvent.Timing.direct(.began, at: 1_000).route(WheelCapture<String?>?.none) { _ in .some(nil) }
        let lifted = WheelEvent.Timing.direct(.ended, at: 1_020).route(begun.capture) { _ in nil }
        #expect(begun.owner == .some(nil))
        #expect(lifted.owner == .some(nil))
        #expect(lifted.capture == WheelCapture(owner: nil, phase: .handoff, timestamp: .milliseconds(1_020)))
    }
}
