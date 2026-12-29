internal import Algorithms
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

@DefaultedCodable @MemberwiseInit(.public) public struct Reaction: SurfaceEffect, ComputeEffect, FieldSource, Simulated {
    struct Grown {
        let grid: SimulationSpace.Grid
        let states: (before: any MTLTexture, after: any MTLTexture)
        let heights: (before: any MTLTexture, after: any MTLTexture)
        let share: Double
        let time: Double

        func lane(_ lane: Int, in unit: parameter_unit = parameter_unit_one, scale: Float = 1, offset: Float = 0) -> Field {
            grid.field(of: states, share: share, lanes: lane..<(lane + 1), unit: unit, scale: scale, offset: offset)
        }

        func height(in unit: parameter_unit, scale: Float) -> Field { grid.field(of: heights, share: share, lanes: 0..<1, unit: unit, scale: scale) }

        private func reached(_ lane: Int, in unit: parameter_unit, scale: Float = 1, offset: Float = 0) -> Field {
            grid.field(share < 1 ? states.before : states.after, lanes: lane..<(lane + 1), unit: unit, scale: scale, offset: offset)
        }

        func field(_ reading: simulation_reaction_quantity, heightScale: Float) -> Field {
            var came: Field { reached(3, in: parameter_unit_one).combined(.above, with: .value(-0.5)) }
            return switch reading {
            case .amount: lane(0)
            case .second: lane(1)
            case .height: height(in: parameter_unit_meter, scale: heightScale)
            case .arrival: Field.value(Float(time)).combined(.over, with: reached(2, in: parameter_unit_second), within: came)
            case .age: reached(2, in: parameter_unit_second, scale: -1, offset: Float(time)).combined(.product, with: came)
            case .distance: reached(3, in: parameter_unit_meter)
            }
        }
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

    private var followed: [Field] { [raised, quieted, rates, pace, grain, walls].compactMap(\.self) }

    public var drivers: EffectDriver { EffectDriver(followed.map(\.drivers)).union([.clock, spots.drivers]) }
    public var authoredColors: [EffectColor] { [primaryColor, secondaryColor] }

    public func hash(into hasher: inout Hasher) {
        withUnsafeBytes(of: parameters) { bytes in unsafe hasher.combine(bytes: bytes) }
        hasher.combine(id)
        hasher.combine(raised)
        hasher.combine(space)
    }

    // --- [READING]

    public func field(_ reading: simulation_reaction_quantity, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        try grown(from: textures, in: frame, into: &graph).field(reading, heightScale: max(parameters.height, .leastNormalMagnitude))
    }

    // --- [DRAWING]

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] { [.drawn(by: self)] }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let space = frame.context.working(for: textures.destination)
        try textures.lit(in: space.displayEncoding, of: frame, label: "Effects.Reaction", into: &graph) { light, picture, graph throws(RenderingError) in
            let inks = authoredColors.map { ink in frame.context.light(ink.opacity(opacity), in: space) }
            let ink = pigment(of: try grown(from: textures, in: frame, into: &graph), in: inks)
            try graph.write([FieldTarget(ink.covering(light), into: picture)], over: FieldBox(SIMD2(1, 1)), of: textures, in: frame)
        }
    }

    private func pigment(of grown: Grown, in inks: [SIMD4<Float>]) -> Field {
        let (scale, offset): (Float, Float) =
            switch parameters.model {
            case .gray_scott: (-2, 2)
            case .fitzhugh_nagumo: (4, 0)
            }
        let ground = grown.lane(1, scale: scale, offset: offset).combined(.least, with: .value(1))
        return ground.combined(.product, with: .value(inks[1])).combined(.over, with: .value(inks[0]), within: grown.lane(0, scale: 4).combined(.least, with: .value(1)))
    }

    // --- [STEPS]

    private func grown(from textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Grown {
        let grid = try grid(in: frame)
        let begun = raised ?? scattered(over: grid)
        let content = try textures.content(for: [begun] + followed, in: frame, into: &graph)
        let solver = with { solver in (solver.opacity, solver.primaryColor, solver.secondaryColor) = (1, .theme(\.accent), .theme(\.accent)) }
        let run = try textures.session.solver(Self.self, as: id, of: .init(solver), in: graph).evolve(
            Self.self, for: .init(space.sides), over: grid.extent, clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try allocator.stream { stream in plan(of: .first, on: stream, over: grid) } },
            step: { stream, step, graph throws(RenderingError) in
                let begins = begins(at: frame.context.looped(step), every: frame.context.loop ?? 0)
                let supplied = try grid.volumes(
                    [
                        (simulation_reaction_role_raised, begins ? begun.beside(quieted) : nil, .rg16Float), (simulation_reaction_role_rates, rates, .rg16Float),
                        (simulation_reaction_role_pace, pace, .r8Unorm), (simulation_reaction_role_grain, grain, .rg16Float), (simulation_reaction_role_openness, walls?.inverted, .rgba8Unorm)
                    ], at: step, showing: content, of: textures, in: frame, into: &graph)
                return [.plan(plan(of: step, on: stream, over: grid, reading: supplied, begins: begins))]
            })
        let states = try run.state.recorded(in: graph).textures(of: simulation_reaction_role_state, at: run.last)
        return Grown(grid: grid, states: states, heights: states, share: run.share, time: run.last.time - (1 - run.share) * run.last.seconds)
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

    private func plan(
        of step: SimulationStep, on stream: Pass.Plan.Stream, over grid: SimulationSpace.Grid, reading supplied: [simulation_reaction_role: Pass.Plan.Resource?] = [:], begins: Bool = true
    ) -> Pass.Plan {
        var parameters = parameters
        parameters.period = 0
        let record = simulation_reaction_step(domain: grid.domain, cells: grid.counts, parameters: parameters, time: Float(step.time), interval: Float(step.seconds), begins: begins ? 1 : 0)
        return Pass.Plan(unsafe simulation_reaction_plan, record, reading: supplied, stream: stream, step: step.index, library: .bundle(EffectLibrary.bundle))
    }

    private func grid(in frame: EffectFrame) throws(RenderingError) -> SimulationSpace.Grid {
        let grid = try space.grid(in: frame)
        let limit = withUnsafePointer(to: parameters) { parameters in unsafe simulation_reaction_maximum_cell(parameters) }
        try RenderingError.require(limit > 0 && limit.isFinite, .parameters)
        func count(_ length: Float, atLeast cells: Int) throws(RenderingError) -> Int {
            let most = Int(simulation_most_side)
            let side = (cells..<(most + 1)).partitioningIndex { side in Double(length) / Double(side) <= limit }
            try RenderingError.require(side <= most, .capacity(Int(exactly: (Double(length) / limit).rounded(.up)) ?? Int.max, limit: most))
            return side
        }
        return try grid.with(cells: SIMD3(count(grid.size.x, atLeast: grid.cells.x), count(grid.size.y, atLeast: grid.cells.y), grid.cells.z))
    }
}
