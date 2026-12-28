internal import CustomDump
internal import Interface
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct ParticleSystemTests {
    @Test(arguments: [(57, 3.4, 193), (92, 1.4, 128), (0, 3, 0)] as [(Double, Double, Int)]) func aFlowStandsFullInItsFirstFrame(_ rate: Double, _ longest: Double, _ born: Int) {
        expectNoDifference(ParticleSystem.Emission.flow(rate: rate).births(at: 0, longest: longest).count, born)
    }

    @Test(arguments: [0.001, 1, 59.999]) func aRateIsTheNumberOfBirthsInASecond(_ start: Double) {
        let flow = ParticleSystem.Emission.flow(rate: 100, lead: 0)
        let first = flow.births(at: start, longest: 3).count
        let next = flow.births(at: start + 1, longest: 3).count
        expectNoDifference(next - first, 100)
    }

    @Test(arguments: [(0.15, 1, 0.05), (0.45, 2, 0.25), (0.69, 2, 0.49), (0.85, 3, 0.05)] as [(Double, Int, Double)]) func nothingIsBornWhileAPulseRests(_ time: Double, _ count: Int, _ age: Double) {
        let births = ParticleSystem.Emission.flow(rate: 10, pulse: .init(on: 0.2, off: 0.5), lead: 0).births(at: time, longest: 3)
        expectNoDifference(births.count, count)
        #expect(abs(births.newestAge - age) < 1e-6)
    }

    @Test func aBurstAppearsAtItsAgeAndKeepsTheOnesBefore() {
        let bursts = ParticleSystem.Emission.bursts(count: 50, times: [2, 1, 9], overlap: 2)
        let births = bursts.births(at: 2.25, longest: 1)
        expectNoDifference(births.count, 100)
        expectNoDifference(births.burstAges, [0.25, 1.25])
        expectNoDifference(bursts.capacity(longest: 1), 100)
    }

    @Test func aSystemThatEndsSaysWhen() {
        expectNoDifference(ParticleSystem.Emission.flow(rate: 100).windows(longest: 3), nil)
        expectNoDifference(ParticleSystem.Emission.flow(rate: 100, total: 200).windows(longest: 3), [0..<5])
        expectNoDifference(ParticleSystem.Emission.bursts(count: 1, times: [4, .nan]).windows(longest: 3), [4..<7])
        expectNoDifference(ParticleSystem.Emission.bursts(count: 1).windows(longest: 3), [])
    }

    @Test func aLifeOfLessThanNothingLeavesABurstUndrawn() {
        let system = ParticleSystem(emission: .bursts(count: 1, times: [0]), flight: .init(lifetime: -2 ... -1), stages: [.init(count: 1, flight: .init(lifetime: -4 ... -3))])
        expectNoDifference(system.passes(context: .idle, budget: .full).count, 0)
    }

    @Test(arguments: [.reduced, .disabled] as [Motion.Policy]) func aStillSkyIsDrawnForAPersonWhoAskedForLessMotionAndABurstIsNot(_ policy: Motion.Policy) {
        let still = EffectBudget.resolve(motionPolicy: policy)
        let confetti = ParticleSystem.confetti.with { system in system.emission = .bursts(count: 20, times: [0]) }
        let drawn = [EffectBudget.full, still].map { budget in
            [ParticleSystem.snow, confetti].map { system in system.passes(context: .idle, budget: budget).count } + [CelebrationBurst(startTime: 0).passes(context: .idle, budget: budget).count]
        }
        expectNoDifference(drawn, [[1, 1, 1], [1, 0, 0]])
    }
}
