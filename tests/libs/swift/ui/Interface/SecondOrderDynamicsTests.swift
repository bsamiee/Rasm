internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Interface
internal import SwiftUI
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct SecondOrderDynamicsTests {
    @Test func invalidParametersReturnNil() {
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

    @Test func dynamicsConvergesAcrossLargeTimeSteps() throws {
        let parameters = try #require(SecondOrderDynamicsParameters(frequency: 8, damping: 0.7))
        let largeStep: TimeInterval = 0.25

        let system = SecondOrderDynamics(parameters: parameters)
        let finalState = (1...20).reduce(SecondOrderDynamics.State<Double>()) { state, step in
            let sample = system.sample(target: 1, at: Double(step) * largeStep, from: state)
            let isFinite = sample.position.isFinite && sample.velocity.isFinite
            #expect(isFinite)
            return sample
        }
        let positionConverged = abs(finalState.position - 1.0) < 0.01
        #expect(positionConverged)
    }

    @Test func underdampedOvershootsWhileOverdampedDoesNot() throws {
        let underdamped = try #require(SecondOrderDynamicsParameters(frequency: 2.5, damping: 0.35, response: 0))
        let overdamped = try #require(SecondOrderDynamicsParameters(frequency: 2.5, damping: 1.6, response: 0))

        func peakPosition(_ parameters: SecondOrderDynamicsParameters) -> Double {
            let system = SecondOrderDynamics(parameters: parameters)
            return (1...240).reduce((state: SecondOrderDynamics.State<Double>(), peak: 0.0)) { current, step in
                let sample = system.sample(target: 1, at: Double(step) / 120, from: current.state)
                return (sample, max(current.peak, sample.position))
            }.peak
        }

        let underdampedOvershot = peakPosition(underdamped) > 1.15
        let overdampedMonotonic = peakPosition(overdamped) <= 1.0001
        #expect(underdampedOvershot)
        #expect(overdampedMonotonic)
    }

    @Test func unitScaleAvoidsEarlySnapAndReachesRest() throws {
        let parameters = try #require(SecondOrderDynamicsParameters(frequency: 3.0, damping: 0.9))
        let system = SecondOrderDynamics(parameters: parameters)

        let earlyState = (1...6).reduce(SecondOrderDynamics.State<Double>()) { state, step in system.sample(target: 1, at: Double(step) / 120, from: state) }
        let stillRunning = !earlyState.isAtRest
        #expect(stillRunning)

        let finalState = (7...366).reduce(earlyState) { state, step in system.sample(target: 1, at: Double(step) / 120, from: state) }
        let atRest = finalState.isAtRest
        let nearTarget = abs(finalState.position - 1.0) < 1e-4
        #expect(atRest)
        #expect(nearTarget)
    }

    @Test func samplingReportsRestAndPreservesVelocityAtRetarget() throws {
        let system = SecondOrderDynamics(parameters: .snappy)
        let active = system.sample(target: 100.0, at: 0.05, from: .init())
        let isRunning = !active.isAtRest
        let positiveVelocity = active.velocity > 0
        let activeVelocity = try #require(active.activeVelocity)
        let merged = SecondOrderDynamics.State(position: active.position, velocity: activeVelocity, at: active.time, target: 100)
        let keptElapsedTime = merged.time == 0.05
        let retargeted = system.sample(target: 200, at: 0.05, from: merged)
        let continuousPosition = retargeted.position == active.position
        let keptVelocity = retargeted.velocity == active.velocity
        #expect(isRunning)
        #expect(positiveVelocity)
        #expect(keptElapsedTime)
        #expect(continuousPosition)
        #expect(keptVelocity)

        let finalValue = system.sample(target: 200, at: 5, from: retargeted)
        let finished = finalValue.isAtRest && finalValue.position == 200
        let rejectedMergeAtRest = finalValue.activeVelocity == nil
        #expect(finished)
        #expect(rejectedMergeAtRest)

        let ballistic = BallisticSpring(spring: .snappy)
        let springSample = ballistic.sample(target: 100.0, at: 0.05, from: .init())
        let springActive = springSample.isActive
        let handoff = try #require(ballistic.handoff(position: springSample.position, velocity: springSample.velocity, at: 0.05))
        let handoffScaledVelocity = handoff.velocity > 0
        let settled = ballistic.sample(target: 100, at: 5, from: handoff)
        let springFinished = !settled.isActive && settled.position == 100
        let handoffRejectedAtRest = ballistic.handoff(position: settled.position, velocity: settled.isActive ? settled.velocity : nil, at: 5) == nil
        let nonFiniteTimeStops = !ballistic.sample(target: 100, at: .nan, from: handoff).isActive
        #expect(springActive)
        #expect(handoffScaledVelocity)
        #expect(springFinished)
        #expect(handoffRejectedAtRest)
        #expect(nonFiniteTimeStops)
    }

    @Test func ballisticSpringBeginsWithRelativeFlickVelocityAndPreservesHandoff() throws {
        let spring = BallisticSpring(spring: .smooth, initialVelocity: -2, initialVelocityScale: 0.5)
        let start = spring.sample(target: 80.0, at: 0, from: .init())
        #expect(start.isActive)
        let initialVelocityMatched = abs(start.velocity - (-160)) < 1e-6
        #expect(initialVelocityMatched)
        let interruption = spring.sample(target: 80, at: 0.05, from: start)
        #expect(interruption.isActive)
        let handoff = try #require(spring.handoff(position: interruption.position, velocity: 48, at: 0.05))
        let retargeted = spring.sample(target: -20, at: 0.05, from: handoff)
        #expect(retargeted.isActive)
        expectNoDifference(retargeted.position, interruption.position)
        let handoffVelocityMatched = abs(retargeted.velocity - 24) < 1e-6
        #expect(handoffVelocityMatched)
    }

    @Test func secondOrderDynamicsSupportsTwoDimensionalVectorArithmetic() {
        let system = SecondOrderDynamics(parameters: .smooth)
        let target = CGPoint.AnimatableData(80, -40)
        let finalState = (1...360).reduce(SecondOrderDynamics.State<CGPoint.AnimatableData>()) { state, step in system.sample(target: target, at: Double(step) / 120, from: state) }
        let atRest = finalState.isAtRest
        let xConverged = abs(finalState.position.first - 80) < 1e-3
        let yConverged = abs(finalState.position.second + 40) < 1e-3
        #expect(atRest)
        #expect(xConverged)
        #expect(yConverged)
    }
}
