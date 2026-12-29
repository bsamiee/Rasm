internal import Containers
public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Imaging
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
public import SimulationLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Crystals: SurfaceEffect, ComputeEffect, FieldSource, Simulated {
    @Init(label: "_") public var parameters: simulation_crystal_parameters = .star
    public var raised: Field? = nil
    public var vapor: Field? = nil
    public var walls: Field? = nil
    public var space: SimulationSpace = SimulationSpace()
    public var opacity: CGFloat = 0.75
    public var primaryColor: EffectColor = .theme(\.accent)
    public var secondaryColor: EffectColor = .theme(\.canvas)
    public var clock: SimulationClock = SimulationClock()
    public var id: Int = 0

    private var followed: [Field] { [raised, vapor, walls].compactMap(\.self) }

    public var drivers: EffectDriver { EffectDriver(followed.map(\.drivers)).union(.clock) }
    public var authoredColors: [EffectColor] { [primaryColor, secondaryColor] }

    public func hash(into hasher: inout Hasher) {
        withUnsafeBytes(of: parameters) { bytes in unsafe hasher.combine(bytes: bytes) }
        hasher.combine(id)
        hasher.combine(raised)
        hasher.combine(space)
    }

    // --- [READING]

    public func field(_ reading: simulation_reaction_quantity, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        try grown(from: textures, in: frame, into: &graph).field(reading, heightScale: 1)
    }

    // --- [DRAWING]

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] { [.drawn(by: self)] }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let space = frame.context.working(for: textures.destination)
        try textures.lit(in: space.displayEncoding, of: frame, label: "Effects.Crystals", into: &graph) { light, picture, graph throws(RenderingError) in
            let inks = authoredColors.map { ink in frame.context.light(ink.opacity(opacity), in: space) }
            let ink = pigment(of: try grown(from: textures, in: frame, into: &graph), in: inks)
            try graph.write([FieldTarget(ink.covering(light), into: picture)], over: FieldBox(SIMD2(1, 1)), of: textures, in: frame)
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
        let content = try textures.content(for: followed, in: frame, into: &graph)
        let solver = with { solver in (solver.opacity, solver.primaryColor, solver.secondaryColor) = (1, .theme(\.accent), .theme(\.accent)) }
        let run = try textures.session.solver(Self.self, as: id, of: .init(solver), in: graph).evolve(
            Self.self, for: .init(space.sides), over: grid.extent, clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try allocator.stream { stream in plan(of: .first, on: stream, over: grid) } },
            step: { stream, step, graph throws(RenderingError) in
                let supplied = try grid.volumes(
                    [
                        (simulation_crystal_role_raised, step.index == 0 ? raised : nil, .r16Float), (simulation_crystal_role_vapor, vapor, .r16Float),
                        (simulation_crystal_role_openness, walls?.inverted, .rgba8Unorm)
                    ], at: step, showing: content, of: textures, in: frame, into: &graph)
                return [.plan(plan(of: step, on: stream, over: grid, reading: supplied))]
            })
        let stream = run.state.recorded(in: graph)
        return Reaction.Grown(
            grid: grid, states: try stream.textures(of: simulation_crystal_role_state, at: run.last), heights: try stream.textures(of: simulation_crystal_role_height, at: run.last), share: run.share,
            time: run.last.time - (1 - run.share) * run.last.seconds)
    }

    private func plan(of step: SimulationStep, on stream: Pass.Plan.Stream, over grid: SimulationSpace.Grid, reading supplied: [simulation_crystal_role: Pass.Plan.Resource?] = [:]) -> Pass.Plan {
        let record = simulation_crystal_step(domain: grid.domain, cells: grid.counts, parameters: parameters, time: Float(step.time), interval: Float(step.seconds))
        return Pass.Plan(unsafe simulation_crystal_plan, record, reading: supplied, stream: stream, step: step.index, library: .bundle(EffectLibrary.bundle))
    }
}
