internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
internal import SimulationLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct ShallowWater: FieldSource, Simulated {
    public enum Reading: String, Codable, Hashable, Sendable {
        case height
        case velocity
        case depth
    }

    public var depth: Float = 1
    public var friction: Float = 0.025
    public var tension: Float = 0.073
    public var viscosity: Float = 1e-6
    public var dispersion: Float = 1
    public var seepage: Float = 0
    public var evaporation: Float = 0
    public var wind: SIMD2<Float> = .zero
    public var cycles: UInt32 = 2
    public var bed: Field? = nil
    public var raised: Field? = nil
    public var inflow: Field? = nil
    public var pressure: Field? = nil
    public var sea: Field? = nil
    public var walls: Field? = nil
    public var movement: Field? = nil
    public var space: SimulationSpace = SimulationSpace()
    public var clock: SimulationClock = SimulationClock()
    public var id: Int = 0

    private var followed: [Field] { [bed, raised, inflow, pressure, sea, walls, movement].compactMap(\.self) }

    public var drivers: EffectDriver { EffectDriver(followed.map(\.drivers)).union(.clock) }

    public func field(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let box = try space.grid(in: frame)
        let grid = box.with(cells: box.domain.cells(near: space.metersAcross / Float(max(space.cells, 1))))
        let content = try textures.content(for: followed, in: frame, into: &graph)
        let run = try textures.session.solver(Self.self, as: id, of: .init(self), in: graph).evolve(
            Self.self, for: .init(space.sides), over: grid.extent, clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try allocator.stream { stream in plan(of: .first, on: stream, over: grid) } },
            step: { stream, step, graph throws(RenderingError) in
                let supplied = try grid.volumes(
                    [
                        (simulation_shallow_role_raised, step.index == 0 ? raised : nil, .rgba32Float), (simulation_shallow_role_bed, bed, .r32Float),
                        (simulation_shallow_role_inflow, inflow, .rgba32Float), (simulation_shallow_role_pressure, pressure, .r32Float), (simulation_shallow_role_sea, sea, .rgba32Float),
                        (simulation_shallow_role_openness, walls?.inverted, .rgba8Unorm), (simulation_shallow_role_velocity, movement, .rg16Float)
                    ], at: step, showing: content, of: textures, in: frame, into: &graph)
                return [.plan(plan(of: step, on: stream, over: grid, reading: supplied))]
            })
        let states = try run.state.recorded(in: graph).textures(of: simulation_shallow_role_state, at: run.last)
        return switch reading {
        case .height: grid.field(of: states, share: run.share, lanes: 0..<1, unit: parameter_unit_meter)
        case .velocity: grid.field(of: states, share: run.share, lanes: 1..<3, unit: parameter_unit_meter_per_second)
        case .depth: grid.field(of: states, share: run.share, lanes: 3..<4, unit: parameter_unit_meter)
        }
    }

    private func plan(
        of step: SimulationStep, on stream: Pass.Plan.Stream, over grid: SimulationSpace.Grid, reading supplied: [simulation_shallow_role: Pass.Plan.Resource?] = [:]
    ) -> Pass.Plan {
        let water = simulation_shallow_water(
            depth: depth, friction: friction, tension: tension, viscosity: viscosity, dispersion: dispersion, seepage: seepage, evaporation: evaporation,
            wind: .init(x: wind.x, y: wind.y), cycles: cycles)
        let record = simulation_shallow_step(domain: grid.domain, cells: grid.counts, water: water, interval: Float(step.seconds))
        return Pass.Plan(unsafe simulation_shallow_plan, record, reading: supplied, stream: stream, step: step.index, library: .bundle(EffectLibrary.bundle))
    }
}
