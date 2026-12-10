internal import CoreGraphics
internal import Foundation
internal import Motion
internal import SwiftUI
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct SecondOrderDynamicsTests {
    @Test
    func invalidParametersReturnNil() {
        let zeroFreq = SecondOrderDynamicsParameters(frequency: 0, damping: 1) == nil
        let negFreq = SecondOrderDynamicsParameters(frequency: -2, damping: 1) == nil
        let nanFreq = SecondOrderDynamicsParameters(frequency: .nan, damping: 1) == nil
        let negDamping = SecondOrderDynamicsParameters(frequency: 2, damping: -0.1) == nil
        let infResponse = SecondOrderDynamicsParameters(frequency: 2, damping: 1, response: .infinity) == nil
        #expect(zeroFreq)
        #expect(negFreq)
        #expect(nanFreq)
        #expect(negDamping)
        #expect(infResponse)
    }

    @Test
    func k2StablePreventsBlowupOnLargeTimeSteps() throws {
        let parameters = try #require(SecondOrderDynamicsParameters(frequency: 8, damping: 0.7))
        let largeStep: TimeInterval = 0.25

        let system = SecondOrderDynamicsSystem<Double>(parameters: parameters)
        let finalState = (0..<20).reduce(into: SecondOrderDynamicsSystem<Double>.State()) { state, _ in
            system.step(state: &state, target: 1.0, deltaTime: largeStep)
            let isFinite = state.position.isFinite && state.velocity.isFinite
            #expect(isFinite)
        }
        let positionConverged = abs(finalState.position - 1.0) < 0.01
        #expect(positionConverged)
    }

    @Test
    func underdampedOvershootsWhileOverdampedDoesNot() throws {
        let underdamped = try #require(SecondOrderDynamicsParameters(frequency: 2.5, damping: 0.35, response: 0))
        let overdamped = try #require(SecondOrderDynamicsParameters(frequency: 2.5, damping: 1.6, response: 0))

        func peakPosition(_ parameters: SecondOrderDynamicsParameters) -> Double {
            let system = SecondOrderDynamicsSystem<Double>(parameters: parameters)
            return (0..<240)
                .reduce(into: (state: SecondOrderDynamicsSystem<Double>.State(), peak: 0.0)) { current, _ in
                    system.step(state: &current.state, target: 1.0, deltaTime: 1.0 / 120.0)
                    current.peak = max(current.peak, current.state.position)
                }
                .peak
        }

        let underdampedOvershot = peakPosition(underdamped) > 1.15
        let overdampedMonotonic = peakPosition(overdamped) <= 1.0001
        #expect(underdampedOvershot)
        #expect(overdampedMonotonic)
    }

    @Test
    func unitScaleAvoidsEarlySnapAndReachesRest() throws {
        let parameters = try #require(SecondOrderDynamicsParameters(frequency: 3.0, damping: 0.9))
        let system = SecondOrderDynamicsSystem<Double>(parameters: parameters)

        let earlyState = (0..<6).reduce(into: SecondOrderDynamicsSystem<Double>.State()) { state, _ in
            system.step(state: &state, target: 1.0, deltaTime: 1.0 / 120.0)
        }
        let stillRunning = !earlyState.isAtRest
        #expect(stillRunning)

        let finalState = (0..<360).reduce(into: earlyState) { state, _ in
            system.step(state: &state, target: 1.0, deltaTime: 1.0 / 120.0)
        }
        let atRest = finalState.isAtRest
        let nearTarget = abs(finalState.position - 1.0) < 1e-4
        #expect(atRest)
        #expect(nearTarget)
    }

    @Test
    func evaluateReturnsNilAtRestAndMergePreservesVelocityInFlight() {
        let system = SecondOrderDynamicsSystem<Double>(parameters: .snappy)
        var dynamicsState = SecondOrderDynamicsSystem<Double>.State()
        let activeValue = system.evaluate(value: 100.0, time: 0.05, state: &dynamicsState)
        let isRunning = activeValue != nil
        let positiveVelocity = dynamicsState.velocity > 0
        let mergedInFlight = system.merge(state: &dynamicsState)
        let timeResetOnMerge = dynamicsState.lastTime == 0
        let keptVelocity = dynamicsState.velocity > 0
        #expect(isRunning)
        #expect(positiveVelocity)
        #expect(mergedInFlight)
        #expect(timeResetOnMerge)
        #expect(keptVelocity)

        let finalValue = system.evaluate(value: 200.0, time: 5.0, state: &dynamicsState)
        let finished = finalValue == nil
        let rejectedMergeAtRest = !system.merge(state: &dynamicsState)
        #expect(finished)
        #expect(rejectedMergeAtRest)

        let ballistic = BallisticSpringAnimation(spring: .snappy)
        var springState = BallisticSpringAnimation.State<Double>()
        let springActive = ballistic.evaluate(value: 100.0, time: 0.05, state: &springState) != nil
        let handoffAccepted = ballistic.handoff(previousVelocity: nil, state: &springState)
        let handoffScaledVelocity = springState.initialVelocity > 0
        let springFinished = ballistic.evaluate(value: 100.0, time: 5.0, state: &springState) == nil
        let handoffRejectedAtRest = !ballistic.handoff(previousVelocity: nil, state: &springState)
        let nonFiniteTimeStops = ballistic.evaluate(value: 100.0, time: .nan, state: &springState) == nil
        #expect(springActive)
        #expect(handoffAccepted)
        #expect(handoffScaledVelocity)
        #expect(springFinished)
        #expect(handoffRejectedAtRest)
        #expect(nonFiniteTimeStops)
    }

    @Test
    func ballisticSpringBeginsWithRelativeFlickVelocityAndPreservesHandoff() throws {
        let animation = BallisticSpringAnimation(spring: .smooth, initialVelocity: -2, initialVelocityScale: 0.5)
        var state = BallisticSpringAnimation.State<Double>()
        _ = try #require(animation.evaluate(value: 80, time: 0, state: &state))
        let initialVelocityMatched = abs(state.lastVelocity - (-160)) < 1e-6
        #expect(initialVelocityMatched)
        #expect(animation.handoff(previousVelocity: 48, state: &state))
        _ = try #require(animation.evaluate(value: -20, time: 0, state: &state))
        let handoffVelocityMatched = abs(state.lastVelocity - 24) < 1e-6
        #expect(handoffVelocityMatched)
    }

    @Test
    func secondOrderDynamicsSupportsTwoDimensionalVectorArithmetic() {
        let system = SecondOrderDynamicsSystem<CGPoint.AnimatableData>(parameters: .smooth)
        let target = CGPoint.AnimatableData(80, -40)
        let finalState = (0..<360).reduce(into: SecondOrderDynamicsSystem<CGPoint.AnimatableData>.State()) { state, _ in
            system.step(state: &state, target: target, deltaTime: 1.0 / 120.0)
        }
        let atRest = finalState.isAtRest
        let xConverged = abs(finalState.position.first - 80) < 1e-3
        let yConverged = abs(finalState.position.second + 40) < 1e-3
        #expect(atRest)
        #expect(xConverged)
        #expect(yConverged)
    }
}
