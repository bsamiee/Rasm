internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Motion
internal import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

private struct DynamicsMotionFixture: Sendable {
    let frameCount: Int
    let targets: [Double]
    let deltas: [CGFloat]
}

private struct FramePacerFixture: Sendable {
    let activeFrames: Int
    let idleFrames: Int
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

private func makeDynamicsMotionFixture(for regime: Regime) -> DynamicsMotionFixture {
    let frames: Int =
        switch regime {
            case .easy: 60
            case .hard: 1_440
        }
    var prng = DeterministicPRNG(seed: 0x1010_0001)
    let targets: [Double] = (0..<frames).map { index in
        index.isMultiple(of: 30) ? prng.nextDouble(in: -320...320) : 120.0
    }
    let deltas: [CGFloat] = (0..<frames).map { _ in
        CGFloat(prng.nextDouble(in: -14...14))
    }
    return DynamicsMotionFixture(frameCount: frames, targets: targets, deltas: deltas)
}

private func makeFramePacerFixture(for regime: Regime) -> FramePacerFixture {
    switch regime {
        case .easy: FramePacerFixture(activeFrames: 120, idleFrames: 120)
        case .hard: FramePacerFixture(activeFrames: 2_400, idleFrames: 2_400)
    }
}

// --- [WORKLOADS]

private func measureSecondOrderAndBallistic(_ fixture: DynamicsMotionFixture) -> Digest {
    let dt = 1.0 / 120.0
    let systems: [SecondOrderDynamicsSystem<Double>] = [
        SecondOrderDynamicsSystem(parameters: .snappy),
        SecondOrderDynamicsSystem(parameters: .smooth),
        SecondOrderDynamicsSystem(parameters: .bouncy),
    ]
    let spring = BallisticSpringAnimation(spring: .snappy, initialVelocity: 4.5)
    let rubber = RubberBand.standard
    let momentum = QuarticMomentum(initialVelocity: 1_800)
    let residual = ResidualScrollCurve(delta: 64)
    var states = systems.map { _ in SecondOrderDynamicsSystem<Double>.State() }
    var springState = BallisticSpringAnimation.State<Double>()
    var accumulator = PixelStepAccumulator(stepSize: 8)

    return Digest.compute { digest in
        let totalSteps: Int = fixture.targets.enumerated().reduce(0) { stepSum, entry in
            let time = Double(entry.offset + 1) * dt
            for sysIndex in systems.indices {
                let sample = systems[sysIndex].evaluate(value: entry.element, time: time, state: &states[sysIndex]) ?? entry.element
                digest.combine(sample)
            }
            let springSample = spring.evaluate(value: entry.element, time: time.truncatingRemainder(dividingBy: 0.4), state: &springState) ?? entry.element
            let momSample = momentum.sample(at: time)
            let overscroll = rubber.offset(for: Double(fixture.deltas[entry.offset]) * 12.0, dimension: 800)
            let res = residual.residual(at: time.truncatingRemainder(dividingBy: 0.25))
            digest.combine(springSample)
            digest.combine(momSample.offset)
            digest.combine(overscroll)
            digest.combine(res)
            return stepSum + (accumulator?.accumulate(fixture.deltas[entry.offset]) ?? 0)
        }
        digest.combine(totalSteps)
    }
}

private func measureFramePacerAndIdleZeroHz(_ fixture: FramePacerFixture) -> Digest {
    let dt = 1.0 / 120.0
    var state = FramePacerState(activity: .active)
    let activeSummary: (ticks: Int, elapsedSum: Double) = (0..<fixture.activeFrames).reduce(into: (ticks: 0, elapsedSum: 0.0)) { acc, frame in
        let ts = Double(frame) * dt
        if let tick = state.recordFrame(timestamp: ts, targetTimestamp: ts + dt) {
            acc.ticks += 1
            acc.elapsedSum += tick.elapsed
        }
    }
    verifyCondition(activeSummary.ticks == fixture.activeFrames, label: "FramePacer active tick count")

    state.updateActivity(.paused)
    verifyCondition(state.isEffectivelyPaused, label: "FramePacer paused state")
    verifyCondition(state.frameRateRange == nil, label: "FramePacer 0.0Hz frameRateRange nil")
    let idleWakeups: Int = (0..<fixture.idleFrames).count { frame in
        let ts = Double(fixture.activeFrames + frame) * dt
        return state.recordFrame(timestamp: ts, targetTimestamp: ts + dt) != nil
    }
    verifyCondition(idleWakeups == 0, label: "FramePacer 0.0Hz idle wakeup invariant")

    return Digest.compute { digest in
        digest.combine(activeSummary.ticks)
        digest.combine(idleWakeups)
        digest.combine(activeSummary.elapsedSum)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    registerRegimes(
        "Motion/SecondOrderAndBallistic",
        profile: .cpu,
        maxIterations: 500,
        build: makeDynamicsMotionFixture,
        measure: measureSecondOrderAndBallistic,
    )
    registerRegimes(
        "Motion/FramePacerAndIdle0Hz",
        profile: .alloc,
        maxIterations: 500,
        build: makeFramePacerFixture,
        measure: measureFramePacerAndIdleZeroHz,
    )
}
