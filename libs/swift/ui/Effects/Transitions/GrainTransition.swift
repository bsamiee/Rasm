internal import EffectsLayout
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SimulationLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GrainTransition: RenderedTransition, Equatable {
    public var sheet: PictureTransition<FlatGeometry>
    public var width: Float
    public var forces: [SimulationRow<simulation_particle_force>]
    public var look: ParticleLook = .inBirthColor
    public var clearing: Float = 0
    public var seed: UInt32 = 0

    public func refusals(in stage: TransitionStage) -> [RenderingError.Refusal] { sheet.refusals(in: stage) }

    public func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) { try pair.stage.changes ? loosen(pair, into: &graph) : sheet.encode(pair, into: &graph) }

    private func loosen(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) {
        let (stage, output) = (pair.stage, pair.output)
        let whole = Float(sheet.duration(in: stage.frame.bounds.size) ?? 1)
        let side = sheet.scene.frame.side > 0 ? sheet.scene.frame.side : 1
        let bounds = side * SIMD2(Float(output.width), Float(output.height)) / Float(min(output.width, output.height))
        let moments = try graph.effectTexture(like: output, format: .rgba32Float, label: "Transition.Moments")
        let before = try shown(at: TransitionStage(progress: 0, frame: stage.frame), of: pair, stating: nil, into: &graph)
        let left = try shown(at: stage, of: pair, stating: moments, into: &graph)
        let moment = Field.laid(moments, over: bounds, from: -bounds / 2, scale: whole, lanes: 0..<1)
        let ending = Following(.particle(.draw, seed: 1), at: [.init(0, whole), .init(1, whole * (1 - clearing))], blend: .linear).answered
        let grains = SimulationRow<simulation_particle_origin>.grains(
            width, of: .laid(before, over: bounds, from: -bounds / 2), leaving: Following(moment), lasting: Following(ending.combined(.difference, with: moment)), seed: seed)
        let system = ParticleSystem(sources: [grains], forces: forces, looks: [look], seed: seed)
        let picture = try system.drawn(after: Double(whole) * stage.progress, across: bounds, over: left, in: stage.frame.context, into: &graph)
        try graph.transferEffect(picture, into: output, from: shading_color_pixel(), to: pair.pixels.output)
    }

    private func shown(at stage: TransitionStage, of pair: TransitionPair, stating moments: (any MTLTexture)?, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let picture = try graph.effectTexture(like: pair.output, format: .rgba16Float, label: "Transition.Sheet")
        let lit = TransitionPair(
            source: pair.source, destination: pair.destination, output: picture, stage: stage, maps: pair.maps, pixels: (pair.pixels.source, pair.pixels.destination, shading_color_pixel()),
            session: pair.session)
        try sheet.encode(lit, stating: moments, into: &graph)
        return picture
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RenderedTransition where Self == GrainTransition {
    public static var coarseSand: Self {
        Self(
            sheet: PictureTransition(FlatGeometry(), scene: effect_transition.coarseSand.scene), width: simulation_particle_grid_source.coarse_sand.width,
            forces: .settling(in: .coarse_sand, spread: 0.8, through: .coarse_sand), clearing: 0.12)
    }

    public static var dust: Self {
        Self(
            sheet: PictureTransition(FlatGeometry(), scene: effect_transition.dust.scene), width: simulation_particle_grid_source.dust.width, forces: .settling(in: .dust, spread: 1, through: .dust),
            clearing: 0.3)
    }
}
