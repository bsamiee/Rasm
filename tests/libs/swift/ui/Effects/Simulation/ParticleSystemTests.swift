internal import CustomDump
internal import Encoding
internal import Interface
internal import Rendering
internal import SimulationLayout
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct ParticleSystemTests {
    private static let birth = simulation_particle_birth(life: 3...3, radius: 0.001...0.001)

    private static func system(_ emissions: simulation_particle_emission...) -> ParticleSystem { ParticleSystem(sources: emissions.map { emission in .burst(.box, emission, of: birth) }) }

    private static func look(_ fields: [String: JSONValue], in stage: String = "simulation_particle_look") throws -> (colors: [[EffectColor]]?, stored: JSONValue?) {
        let content = JSONValue.object(["covers": .bool(false), "fade_start": .number(1), "record": .object(["stage": .string(stage)])].merging(fields) { _, stated in stated })
        let parts = DesignParts(knowing: .effects, relativeTo: nil, within: content, holding: [:])
        let look = try parts.decoded(ParticleLook.self, from: content, at: "look")
        return try (look.colors, parts.encoded(look)["colors"])
    }

    // --- [SOURCES]

    @Test func aSystemThatEndsSaysWhen() {
        let frame = EffectFrame(size: .zero, budget: .full)
        expectNoDifference(Self.system(.init(rate: 100)).animationWindows(in: frame), nil)
        expectNoDifference(Self.system(.init(rate: 100, most: 200)).animationWindows(in: frame), [0..<5])
        expectNoDifference(Self.system(.init(rate: 100, start: 1, length: 2)).animationWindows(in: frame), [1..<6])
        expectNoDifference(Self.system(.init(burst: 1, start: 4), .init(burst: 1, on: 1, off: 1)).animationWindows(in: frame), nil)
        expectNoDifference(Self.system(.init(burst: 1, start: 4)).animationWindows(in: frame), [4..<7])
        expectNoDifference(Self.system(.init()).animationWindows(in: frame), [])
        expectNoDifference(Self.system(.init(burst: 1, on: 1, off: 1, most: 2)).animationWindows(in: frame), [0..<5])
    }

    @Test func aChildListedBeforeItsParentIsHeldAndOutlivesIt() {
        func lasting(_ life: Float) -> simulation_particle_birth { .init(life: life...life, radius: 0.001...0.001) }
        let system = ParticleSystem(sources: [.children(3, of: 1, birth: lasting(2)), .burst(.box, .init(burst: 2), of: lasting(1))])
        #expect(system.most() >= 8)
        expectNoDifference(system.animationWindows(in: EffectFrame(size: .zero, budget: .full)), [0..<3])
    }

    @Test(arguments: [-1, 1, 16]) func aChildNamesAParentOfItsSystem(_ parent: Int) {
        let system = ParticleSystem(sources: [.children(1, of: parent, birth: Self.birth)])
        expectNoDifference(system.refusals(in: EffectFrame(size: .zero)).map(\.place), ["sources[0].parents"])
    }

    @Test func aStoreHoldsTheBurstsThatLiveAtOnce() { #expect(Self.system(.init(burst: 50, start: 1), .init(burst: 50, start: 2)).most() >= 100) }

    @Test func aLifeOfLessThanNothingLeavesABurstUndrawn() {
        let system = ParticleSystem(sources: [.burst(.box, .init(burst: 1), of: .init(life: -2 ... -1, radius: 0.001...0.001))])
        expectNoDifference(system.passes(in: EffectFrame(size: .zero)).count, 0)
    }

    @Test(arguments: [.reduced, .disabled] as [Motion.Policy]) func aStillSkyIsDrawnForAPersonWhoAskedForLessMotionAndABurstIsNot(_ policy: Motion.Policy) {
        let still = EffectBudget.resolve(motionPolicy: policy)
        let drawn = [EffectBudget.full, still].map { budget in [ParticleSystem.snow, .celebration(at: 0)].map { system in system.passes(in: EffectFrame(size: .zero, budget: budget)).count } }
        expectNoDifference(drawn, [[1, 1], [1, 0]])
        #expect(!EffectBudget.resolve(motionPolicy: policy, load: .critical).permitsShaders)
    }

    // --- [LOOKS]

    @Test(arguments: [([:], nil, .null), (["colors": .null], nil, .null), (["colors": .array([])], [], .array([]))] as [([String: JSONValue], [[EffectColor]]?, JSONValue)])
    func aLookTellsNoColorsFromAnEmptyRamp(fields: [String: JSONValue], colors: [[EffectColor]]?, stored: JSONValue) throws {
        let read = try Self.look(fields)
        expectNoDifference(read.colors, colors)
        expectNoDifference(read.stored, stored)
    }

    @Test func aLookRefusesTheRecordOfAnotherStage() {
        let error = #expect(throws: RenderingError.self) { try Self.look([:], in: "simulation_particle_reading") }
        #expect(error?.refusal?.reason == .unfit)
    }
}
