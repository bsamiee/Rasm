public import Color
public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
public import SimulationLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Crystals: SurfaceEffect, ComputeEffect, FieldSource, Simulated {
    @Init(label: "_") public var parameters: simulation_crystal_parameters = .star
    public var raised: Field? = nil
    public var vapor: Field? = nil
    public var walls: Field? = nil
    public var space: SimulationSpace = SimulationSpace()
    public var opacity: CGFloat = 0.75
    public var primaryColor: EffectColor = .theme(.accent)
    public var secondaryColor: EffectColor = .theme(.canvas)
    public var clock: SimulationClock = SimulationClock()
    public var id: Int = 0

    private var followed: [Field] { [raised, vapor, walls].compactMap(\.self) }

    public var drivers: EffectDriver { EffectDriver(followed.map(\.drivers)).union(.clock) }
    public var authoredColors: [EffectColor] { [primaryColor, secondaryColor] }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { parameters.refusals }

    public func hash(into hasher: inout Hasher) {
        parameters.hash(into: &hasher)
        hasher.combine(id)
        hasher.combine(raised)
        hasher.combine(space)
    }

    // --- [READING]

    public func field(_ reading: simulation_reaction_quantity, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        try grown(from: textures, in: frame, into: &graph).field(reading, heightScale: 1)
    }

    // --- [DRAWING]

    public func passes(in _: EffectFrame) -> [EffectPass] { [.drawn(by: self)] }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.inked(by: authoredColors, opacity: opacity, in: frame, label: "Effects.Crystals", into: &graph) { inks, graph throws(RenderingError) in
            pigment(of: try grown(from: textures, in: frame, into: &graph), in: inks)
        }
    }

    private func pigment(of grown: Reaction.Grown, in inks: [SIMD4<Float>]) -> Field {
        let height = grown.height(in: parameter_unit_one, scale: Float(space.cells) / space.metersAcross)
        let tint = Field.value(inks[0]).combined(.over, with: .value(inks[1]), within: height.combined(.least, with: .value(1)))
        return tint.combined(.product, with: grown.lane(0))
    }

    func ice(of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        try grown(from: textures, in: frame, into: &graph).states.after
    }

    // --- [STEPS]

    private func grown(from textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Reaction.Grown {
        let grid = try space.grid(in: frame)
        let solver = ComputeEffectSession.Identity(ComputeEffectSession.RecordKey(parameters), raised, vapor, walls, space, clock)
        let run = try grid.evolve(
            Self.self, as: id, of: solver, by: clock, over: textures, in: frame, into: &graph, raising: (simulation_crystal_role.raised, raised, .r16Float),
            reading: [(simulation_crystal_role.vapor, vapor, .r16Float), (simulation_crystal_role.openness, walls?.inverted, .rgba8Unorm)]
        ) { step, stream, supplied, _ in
            let record = simulation_crystal_step(domain: grid.domain, cells: grid.counts, parameters: parameters, time: Float(step.time), interval: Float(step.seconds))
            return Pass.Plan(unsafe simulation_crystal_plan, record, reading: supplied, stream: stream, step: step.index, library: .bundle(EffectLibrary.bundle))
        }
        let stream = run.state.recorded(in: graph)
        return Reaction.Grown(
            grid: grid, states: try stream.textures(of: simulation_crystal_role.state, at: run.last), heights: try stream.textures(of: simulation_crystal_role.height, at: run.last), share: run.share,
            time: run.last.time - (1 - run.share) * run.last.seconds)
    }
}
