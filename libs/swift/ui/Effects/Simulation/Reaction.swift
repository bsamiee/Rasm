public import CoreGraphics
internal import EffectsLayout
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import SchedulingLayout
internal import ShadingLayout
public import SimulationLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Reaction: SurfaceEffect, ComputeEffect, FieldSource {
    public enum Reading: Hashable, Sendable {
        case amount
        case second
        case height
        case age
        case distance
    }

    private struct Grown {
        let grid: SimulationSpace.Grid
        let states: (before: any MTLTexture, after: any MTLTexture)
        let share: Double
        let time: Double

        var reached: any MTLTexture { share < 1 ? states.before : states.after }
    }

    @Init(label: "_") public var parameters: simulation_reaction_parameters = .maze
    public var spots: Scatter = Scatter(spacing: 1.0 / 6, size: 0.03, density: 1, seed: 15)
    public var raised: Field? = nil
    public var quieted: Field? = nil
    public var starts: [Double] = []
    public var rates: Field? = nil
    public var pace: Field? = nil
    public var grain: Field? = nil
    public var walls: Field? = nil
    public var space: SimulationSpace = SimulationSpace()
    public var opacity: CGFloat = 0.75
    public var primaryColor: EffectColor = .theme(\.accent)
    public var secondaryColor: EffectColor = .theme(\.canvas)
    public var clock: SimulationClock = SimulationClock()
    public var id: Int = 0

    public var drivers: EffectDriver { EffectDriver([raised, quieted, rates, pace, grain, walls].compactMap { field in field?.drivers }).union([.clock, spots.drivers]) }
    public var authoredColors: [EffectColor] { [primaryColor, secondaryColor] }

    public func hash(into hasher: inout Hasher) {
        withUnsafeBytes(of: parameters) { bytes in unsafe hasher.combine(bytes: bytes) }
        hasher.combine(id)
        hasher.combine(raised)
        hasher.combine(space)
    }

    // --- [READING]

    public func field(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        field(reading, of: try grown(from: textures, in: frame, into: &graph))
    }

    private func field(_ reading: Reading, of grown: Grown) -> Field {
        switch reading {
        case .amount: return grown.grid.field(of: grown.states, share: grown.share, lanes: 0..<1, unit: parameter_unit_one)
        case .second: return grown.grid.field(of: grown.states, share: grown.share, lanes: 1..<2, unit: parameter_unit_one)
        case .height: return grown.grid.field(of: grown.states, share: grown.share, lanes: 0..<1, unit: parameter_unit_meter, scale: max(parameters.height, .leastNormalMagnitude))
        case .age:
            let came = grown.grid.field(grown.reached, lanes: 3..<4, unit: parameter_unit_one).combined(.above, with: .value(-0.5))
            return grown.grid.field(grown.reached, lanes: 2..<3, unit: parameter_unit_second, scale: -1, offset: Float(grown.time)).combined(.product, with: came)
        case .distance: return grown.grid.field(grown.reached, lanes: 3..<4, unit: parameter_unit_meter)
        }
    }

    // --- [DRAWING]

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] { [.drawn(by: self)] }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let space = frame.context.working(for: textures.destination)
        let light = try textures.source.map { _ throws(RenderingError) in try textures.working(in: space.displayEncoding, of: frame, into: &graph).picture }
        let inks = authoredColors.map { ink in
            let light = frame.context.straight(ink, in: space)
            return light * SIMD4(light.w, light.w, light.w, 1) * Float(opacity.unit)
        }
        let ink = pigment(of: try grown(from: textures, in: frame, into: &graph), in: inks)
        let behind = light.map { light in Field.picture(.texture(light), sampling: .nearest).combined(.product, with: ink.inverted, lanes: (.each, .w)) }
        let picture = try graph.effectTexture(like: textures.destination, format: .rgba16Float, label: "Effects.Reaction")
        let shown = behind.map { behind in ink.combined(.sum, with: behind) } ?? ink
        try graph.encode(Pass.fields([FieldTarget(shown, into: picture)], over: FieldBox(SIMD2(Float(picture.width), Float(picture.height)))).passes)
        try textures.present(picture, as: metal_pixel_encoding(encoding: space.displayEncoding, alpha: .premultiplied), in: frame, into: &graph)
    }

    private func pigment(of grown: Grown, in inks: [SIMD4<Float>]) -> Field {
        let (scale, offset): (Float, Float) =
            switch parameters.model {
            case .gray_scott: (-2, 2)
            case .fitzhugh_nagumo: (4, 0)
            }
        let ground = grown.grid.field(of: grown.states, share: grown.share, lanes: 1..<2, unit: parameter_unit_one, scale: scale, offset: offset).combined(.least, with: .value(1))
        let dye = grown.grid.field(of: grown.states, share: grown.share, lanes: 0..<1, unit: parameter_unit_one, scale: 4).combined(.least, with: .value(1))
        return ground.combined(.product, with: .value(inks[1])).combined(.over, with: .value(inks[0]), within: dye)
    }

    // --- [STEPS]

    private func grown(from textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Grown {
        let grid = try grid(in: frame)
        let begun = raised ?? scattered(over: grid)
        let content = try textures.content(for: [begun, quieted, rates, pace, grain, walls], in: frame, into: &graph)
        let (stream, last, share) = try textures.session.shared.instance(id).evolve(
            Self.self, for: (space.across, space.down, space.inward), over: grid.extent, clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in
                let stream = Pass.Plan.Stream()
                try stream.allocate(plan(of: .first, on: stream, over: grid, reading: [:]), on: allocator.device, reusing: allocator.earlier)
                allocator.track(stream.allocations)
                return stream
            },
            step: { stream, step, graph throws(RenderingError) in
                let begins = begins(at: frame.context.looped(step), every: frame.context.loop ?? 0)
                let followed: [(role: simulation_reaction_role, field: Field?, format: MTLPixelFormat)] = [
                    (simulation_reaction_role_raised, begins ? begun.beside(quieted) : nil, .rg16Float), (simulation_reaction_role_rates, rates, .rg16Float),
                    (simulation_reaction_role_pace, pace, .r8Unorm), (simulation_reaction_role_grain, grain, .rg16Float), (simulation_reaction_role_openness, walls?.inverted, .rgba8Unorm)
                ]
                let supplied = try grid.volumes(followed, at: step, showing: content, of: textures, in: frame, into: &graph)
                try graph.encode(plan(of: step, on: stream, over: grid, reading: supplied, begins: begins))
            })
        let states = stream.states(of: simulation_reaction_role_state, at: last.index)
        switch (states.before?.texture, states.current?.texture) {
        case let (before?, after?): return Grown(grid: grid, states: (before, after), share: share, time: last.time - (1 - share) * last.seconds)
        case (nil, _), (_, nil): throw .unmet(.requiredInput)
        }
    }

    private func begins(at step: SimulationStep, every seconds: Double) -> Bool {
        let (from, period) = (step.time - step.seconds, Double(parameters.period))
        func falls(_ start: Double) -> Bool { start > from && start <= step.time }
        return step.index == 0 || starts.contains { start in falls(start) || falls(start + seconds) } || (period > 0 && (step.time / period).rounded(.down) > (from / period).rounded(.down))
    }

    private func scattered(over grid: SimulationSpace.Grid) -> Field {
        let meters = Double(space.metersAcross)
        var spots = spots
        (spots.spacing, spots.attraction) = (spots.spacing * meters, spots.attraction * meters)
        spots.size = spots.size.scaled(by: meters)
        return spots.covered(at: field_placement(basis: .site, origin: .init(x: 0.5 * grid.size.x, y: 0.5 * grid.size.y, z: 0), turn: .init()), softness: 0.25, stream: "reaction")
    }

    private func record(of step: SimulationStep, over grid: SimulationSpace.Grid, begins: Bool) -> simulation_reaction_step {
        var record = simulation_reaction_step()
        record.domain = grid.domain
        record.cells = (UInt32(grid.cells.x), UInt32(grid.cells.y), UInt32(grid.cells.z))
        (record.parameters, record.time, record.interval, record.begins) = (parameters, Float(step.time), Float(step.seconds), begins ? 1 : 0)
        record.parameters.period = 0
        return record
    }

    private func plan(
        of step: SimulationStep, on stream: Pass.Plan.Stream, over grid: SimulationSpace.Grid, reading supplied: [simulation_reaction_role: Pass.Plan.Resource?],
        begins: Bool = true
    ) -> Pass.Plan {
        Pass.Plan(simulation_reaction_plan, record(of: step, over: grid, begins: begins), reading: supplied, stream: stream, step: step.index, library: .bundle(EffectLibrary.bundle))
    }

    private func grid(in frame: EffectFrame) throws(RenderingError) -> SimulationSpace.Grid {
        let grid = try space.grid(in: frame)
        var asked = record(of: .first, over: grid, begins: true)
        asked.parameters.spacing = 0
        var (request, refusal) = (scheduling_request(), unsafe scheduling_refusal())
        _ = unsafe simulation_reaction_plan(&asked, &request, nil, 0, &refusal)
        let finer = unsafe 1.01 * refusal.least / Double(parameters.spacing) * Double(max(space.cells, 1))
        var fitted = space
        fitted.cells = finer > Double(space.cells) && finer <= Double(simulation_most_side) ? 64 * Int((finer / 64).rounded(.up)) : space.cells
        return try fitted.grid(in: frame)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------
