internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Interface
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
    let targets: [Double] = (0..<frames).map { index in index.isMultiple(of: 30) ? Double.random(in: -320...320, using: &prng) : 120.0 }
    let deltas: [CGFloat] = (0..<frames).map { _ in CGFloat.random(in: -14...14, using: &prng) }
    return DynamicsMotionFixture(frameCount: frames, targets: targets, deltas: deltas)
}

private func makeFramePacerFixture(for regime: Regime) -> FramePacerFixture {
    switch regime {
    case .easy: FramePacerFixture(activeFrames: 120, idleFrames: 120)
    case .hard: FramePacerFixture(activeFrames: 2_400, idleFrames: 2_400)
    }
}

// --- [WORKLOADS]

private func measureSecondOrderAndBallistic(_ fixture: DynamicsMotionFixture) -> Int {
    let dt = 1.0 / 120.0
    let systems: [SecondOrderDynamics] = [.init(parameters: .snappy), .init(parameters: .smooth), .init(parameters: .bouncy)]
    let spring = BallisticSpring(spring: .snappy, initialVelocity: 4.5)
    let rubber = RubberBand.standard
    let momentum = QuarticMomentum(initialVelocity: 1_800)
    let residual = ResidualScrollCurve(delta: 64)
    var states = systems.map { _ in SecondOrderDynamics.State<Double>() }
    var springState = BallisticSpring.State<Double>()
    var accumulator = PixelStepAccumulator(stepSize: 8)

    var digest = Hasher()
    let totalSteps: Int = fixture.targets.enumerated().reduce(0) { stepSum, entry in
        let time = Double(entry.offset + 1) * dt
        systems.indices.forEach { sysIndex in
            let sample = systems[sysIndex].sample(target: entry.element, at: time, from: states[sysIndex])
            states[sysIndex] = sample
            digest.combine(sample.position)
        }
        springState = spring.sample(target: entry.element, at: time.truncatingRemainder(dividingBy: 0.4), from: springState)
        let momSample = momentum.sample(at: time)
        let overscroll = rubber.offset(for: Double(fixture.deltas[entry.offset]) * 12.0, dimension: 800)
        let res = residual.residual(at: time.truncatingRemainder(dividingBy: 0.25))
        digest.combine(springState.position)
        digest.combine(momSample.offset)
        digest.combine(overscroll)
        digest.combine(res)
        return stepSum + (accumulator?.accumulate(fixture.deltas[entry.offset]) ?? 0)
    }
    digest.combine(totalSteps)
    return digest.finalize()
}

@MainActor private func measureFramePacerAndIdleZeroHz(_ fixture: FramePacerFixture) -> Int {
    let dt = 1.0 / 120.0
    var ticks = 0
    var elapsedSum = 0.0
    let pacer = FramePacer { tick in
        ticks += 1
        elapsedSum += tick.elapsed
    }
    (0..<fixture.activeFrames).forEach { frame in
        let timestamp = Double(frame) * dt
        pacer.receiveFrame(timestamp: timestamp, targetTimestamp: timestamp + dt)
    }
    let activeTicks = ticks
    precondition(activeTicks == fixture.activeFrames, "FramePacer active tick count")

    pacer.updateActivity(.paused)
    precondition(pacer.isPaused && pacer.activity.effectiveHz == 0, "FramePacer paused at 0 Hz")
    (fixture.activeFrames..<(fixture.activeFrames + fixture.idleFrames)).forEach { frame in
        let timestamp = Double(frame) * dt
        pacer.receiveFrame(timestamp: timestamp, targetTimestamp: timestamp + dt)
    }
    let idleWakeups = ticks - activeTicks
    precondition(idleWakeups == 0, "FramePacer 0.0Hz idle wakeup invariant")

    var digest = Hasher()
    digest.combine(activeTicks)
    digest.combine(idleWakeups)
    digest.combine(elapsedSum)
    return digest.finalize()
}

// --- [COMPOSITION] ---------------------------------------------------------------------

let benchmarks: @Sendable () -> Void = {
    register("Motion/SecondOrderAndBallistic", over: .regimes, profile: .cpu, maxIterations: 500, build: makeDynamicsMotionFixture) { fixture, _ in measureSecondOrderAndBallistic(fixture) }
    register("Motion/FramePacerAndIdle0Hz", over: .regimes, profile: .alloc, maxIterations: 500, build: makeFramePacerFixture) { fixture, _ in await measureFramePacerAndIdleZeroHz(fixture) }
}
