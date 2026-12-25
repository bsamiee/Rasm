internal import Algorithms
internal import CustomDump
internal import Foundation
internal import Interface
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct SecondOrderDynamicsTests {
    @Test(arguments: [
        (0, 1, 0, false), (1e-3, 1, 0, true), (Double.leastNonzeroMagnitude, 1, 0, false), (-2, 1, 0, false), (.nan, 1, 0, false), (.infinity, 1, 0, false), (2, -0.1, 0, false), (2, 0, 0, true),
        (2, 1, Double.infinity, false)
    ]) func parametersOutsideTheOscillatorAreRefused(frequency: Double, damping: Double, response: Double, isAccepted: Bool) {
        expectNoDifference(SecondOrderDynamics(frequency: frequency, damping: damping, response: response) != nil, isAccepted)
    }

    @Test(arguments: [0.3, 1, 1.7], [1, 3, 8]) func motionFollowsTheClosedFormOfADampedOscillatorAtAnyFrameRate(damping: Double, frameCount: Int) throws {
        let (frequency, response, start, launchVelocity, previousTarget, target, duration) = (2.0, 0.25, 2.0, 3.0, 7.0, 12.0, 0.25)
        let system = try #require(SecondOrderDynamics(frequency: frequency, damping: damping, response: response))
        let initial = SecondOrderDynamics.State(position: start, velocity: launchVelocity, target: previousTarget)
        let sampled = (1...frameCount).reduce(initial) { state, frame in system.sample(target: target, at: duration * Double(frame) / Double(frameCount), from: state) }

        let natural = 2 * Double.pi * frequency
        let offset = start - target
        let velocity = launchVelocity + (target - previousTarget) * natural * damping * response
        let drift = velocity + damping * natural * offset
        let decay = exp(-damping * natural * duration)
        let discriminant = 1 - damping * damping
        let expected =
            switch discriminant {
            case 0: decay * (offset + drift * duration)
            case 0...: decay * (offset * cos(natural * discriminant.squareRoot() * duration) + drift / (natural * discriminant.squareRoot()) * sin(natural * discriminant.squareRoot() * duration))
            default:
                decay * (offset * cosh(natural * (-discriminant).squareRoot() * duration) + drift / (natural * (-discriminant).squareRoot()) * sinh(natural * (-discriminant).squareRoot() * duration))
            }
        #expect(abs(sampled.position - (target + expected)) < 1e-6)
        #expect(!sampled.isAtRest)
    }

    @Test(arguments: [(0.35, 1 + exp(-Double.pi * 0.35 / (1 - 0.35 * 0.35).squareRoot())), (1.6, 1)]) func dampingBelowOneAloneOvershoots(damping: Double, peak: Double) throws {
        let system = try #require(SecondOrderDynamics(frequency: 2.5, damping: damping))
        let positions = (1...2_400).map { step in system.sample(target: 1, at: Double(step) / 1_200, from: .init()).position }
        #expect(abs((positions.max() ?? 0) - peak) < 1e-4)
    }

    @Test func aSmallDistanceMovesFirstAndThenRests() throws {
        let system = try #require(SecondOrderDynamics(frequency: 3, damping: 0.9))
        let states = (1...366).reductions(SecondOrderDynamics.State<Double>()) { state, step in system.sample(target: 1, at: Double(step) / 120, from: state) }
        #expect(!states[6].isAtRest)
        #expect(states[366].isAtRest)
        expectNoDifference(states[366].position, 1)
    }

    @Test func aNewTargetKeepsPositionAndVelocity() {
        let moving = SecondOrderDynamics.snappy.sample(target: 100.0, at: 0.05, from: .init())
        let retargeted = SecondOrderDynamics.snappy.sample(target: 200, at: 0.05 + 1e-9, from: moving)
        #expect(abs(retargeted.position - moving.position) < 1e-3)
        #expect(abs(retargeted.velocity - moving.velocity) < 1e-3)
    }
}
