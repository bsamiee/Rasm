internal import CustomDump
internal import Interface
internal import SimulationLayout
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct ParticleSystemTests {
    private static let birth = simulation_particle_birth(life: 3...3, radius: 0.001...0.001)

    private static func system(_ emissions: simulation_particle_emission...) -> ParticleSystem { ParticleSystem(sources: emissions.map { emission in .burst(.box, emission, of: birth) }) }

    @Test func aSystemThatEndsSaysWhen() {
        let frame = EffectFrame(size: .zero, budget: .full)
        expectNoDifference(Self.system(.init(rate: 100)).animationWindows(in: frame), nil)
        expectNoDifference(Self.system(.init(rate: 100, most: 200)).animationWindows(in: frame), [0..<5])
        expectNoDifference(Self.system(.init(rate: 100, start: 1, length: 2)).animationWindows(in: frame), [1..<6])
        expectNoDifference(Self.system(.init(burst: 1, start: 4), .init(burst: 1, on: 1, off: 1)).animationWindows(in: frame), nil)
        expectNoDifference(Self.system(.init(burst: 1, start: 4)).animationWindows(in: frame), [4..<7])
        expectNoDifference(Self.system(.init()).animationWindows(in: frame), [])
    }

    @Test func aStoreHoldsTheBurstsThatLiveAtOnce() { #expect(Self.system(.init(burst: 50, start: 1), .init(burst: 50, start: 2)).most() >= 100) }

    @Test func aLifeOfLessThanNothingLeavesABurstUndrawn() {
        let system = ParticleSystem(sources: [.burst(.box, .init(burst: 1), of: .init(life: -2 ... -1, radius: 0.001...0.001))])
        expectNoDifference(system.passes(context: .idle, budget: .full).count, 0)
    }

    @Test(arguments: [.reduced, .disabled] as [Motion.Policy]) func aStillSkyIsDrawnForAPersonWhoAskedForLessMotionAndABurstIsNot(_ policy: Motion.Policy) {
        let still = EffectBudget.resolve(motionPolicy: policy)
        let drawn = [EffectBudget.full, still].map { budget in [ParticleSystem.snow, .celebration(at: 0)].map { system in system.passes(context: .idle, budget: budget).count } }
        expectNoDifference(drawn, [[1, 1], [1, 0]])
        #expect(!EffectBudget.resolve(motionPolicy: policy, load: .critical).permitsShaders)
    }
}
