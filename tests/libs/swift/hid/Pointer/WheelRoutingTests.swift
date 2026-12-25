internal import AppKit
internal import CustomDump
internal import Foundation
internal import Pointer
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Step: Sendable {
    let timing: WheelEvent.Timing
    let offered: String?
    let owner: String?
    let starts: Bool
    let replaced: String?

    static func fingers(_ phase: NSEvent.Phase, at timestamp: TimeInterval, offering offered: String? = "other", owner: String?, starts: Bool = false, replacing replaced: String? = nil) -> Self {
        Self(timing: WheelEvent.Timing(direct: phase, timestamp: timestamp), offered: offered, owner: owner, starts: starts, replaced: replaced)
    }

    static func momentum(_ phase: NSEvent.Phase, at timestamp: TimeInterval, owner: String?) -> Self {
        Self(timing: WheelEvent.Timing(direct: [], timestamp: timestamp, momentum: phase), offered: "other", owner: owner, starts: false, replaced: nil)
    }
}

private struct Gesture: CustomTestStringConvertible, Sendable {
    let testDescription: String
    var policy = WheelRoutingPolicy(momentumHandoff: .milliseconds(100))
    let steps: [Step]
}

private let gestures: [Gesture] = [
    Gesture(
        testDescription: "momentum inside the handoff stays with the owner of the gesture until it ends",
        steps: [
            .fingers(.began, at: 1, offering: "list", owner: "list", starts: true), .fingers(.changed, at: 1.02, owner: "list"), .fingers(.ended, at: 1.04, owner: "list"),
            .momentum(.began, at: 1.13, owner: "list"), .momentum(.changed, at: 1.5, owner: "list"), .momentum(.ended, at: 1.6, owner: "list"), .momentum(.changed, at: 1.61, owner: nil)
        ]),
    Gesture(
        testDescription: "momentum past the handoff has no owner",
        steps: [.fingers(.began, at: 1, offering: "list", owner: "list", starts: true), .fingers(.ended, at: 1.04, owner: "list"), .momentum(.began, at: 1.15, owner: nil)]),
    Gesture(
        testDescription: "a second gesture before momentum replaces the owner",
        steps: [
            .fingers(.began, at: 1, offering: "list", owner: "list", starts: true), .fingers(.ended, at: 1.04, owner: "list"),
            .fingers(.began, at: 1.08, offering: "map", owner: "map", starts: true, replacing: "list"), .fingers(.changed, at: 1.1, owner: "map")
        ]),
    Gesture(
        testDescription: "a cancelled gesture hands nothing to momentum",
        steps: [.fingers(.began, at: 1, offering: "list", owner: "list", starts: true), .fingers(.cancelled, at: 1.02, owner: "list"), .momentum(.began, at: 1.03, owner: nil)]),
    Gesture(testDescription: "a change nothing began starts a gesture", steps: [.fingers(.changed, at: 1, offering: "list", owner: "list", starts: true), .fingers(.changed, at: 1.02, owner: "list")]),
    Gesture(
        testDescription: "a policy refusing orphans leaves that change unowned", policy: WheelRoutingPolicy(admitsOrphanChange: false),
        steps: [.fingers(.changed, at: 1, owner: nil), .fingers(.began, at: 1.02, offering: "list", owner: "list", starts: true)]),
    Gesture(
        testDescription: "a wheel notch during a gesture takes its own target and leaves the gesture alone",
        steps: [
            .fingers(.began, at: 1, offering: "list", owner: "list", starts: true), .fingers([], at: 1.02, offering: "map", owner: "map", starts: true), .fingers(.changed, at: 1.04, owner: "list")
        ]),
    Gesture(
        testDescription: "events out of order and resting fingers move nothing",
        steps: [
            .fingers(.mayBegin, at: 0.9, owner: nil), .fingers(.began, at: 1, offering: "list", owner: "list", starts: true), .fingers(.changed, at: 0.5, owner: nil),
            .fingers(.changed, at: .nan, owner: nil), .fingers(.changed, at: 1.02, owner: "list")
        ]),
    Gesture(
        testDescription: "a new gesture starts although the last one was stamped later than now",
        steps: [
            .fingers(.began, at: 900, offering: "list", owner: "list", starts: true), .fingers(.changed, at: 1, owner: nil),
            .fingers(.began, at: 1.02, offering: "map", owner: "map", starts: true, replacing: "list"), .fingers(.changed, at: 1.04, owner: "map")
        ]),
    Gesture(
        testDescription: "a gesture no target takes stays unowned",
        steps: [.fingers(.began, at: 1, offering: nil, owner: nil), .fingers(.ended, at: 1.02, owner: nil), .momentum(.began, at: 1.03, owner: nil)])
]

// --- [TESTS] ---------------------------------------------------------------------------

struct WheelRoutingTests {
    @Test(arguments: gestures) fileprivate func eachEventReachesTheOwnerOfItsGesture(_ gesture: Gesture) {
        var capture: WheelCapture<String>?
        gesture.steps.enumerated().forEach { index, step in
            var replaced: String?
            let routed = step.timing.route(capture, policy: gesture.policy) { prior in
                replaced = prior
                return step.offered
            }
            capture = routed.capture
            expectNoDifference(routed.owner, step.owner, "Step \(index)")
            expectNoDifference(routed.startsSequence, step.starts, "Step \(index)")
            expectNoDifference(replaced, step.replaced, "Step \(index)")
        }
    }
}
