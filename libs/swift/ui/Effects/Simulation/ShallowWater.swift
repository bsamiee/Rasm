internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
public import SimulationLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct ShallowWater: FieldSource, Simulated {
    public enum Reading: String, Codable, Hashable, Sendable {
        case height
        case velocity
        case depth
    }

    @Init(label: "_") public var water: simulation_shallow_water = .clean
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

    public var drivers: EffectDriver { followed.drivers.union(.clock) }
    public var authoredColors: [EffectColor] { followed.authoredColors }

    private var followed: [Field] { [bed, raised, inflow, pressure, sea, walls, movement].compactMap(\.self) }

    public func hash(into hasher: inout Hasher) {
        water.hash(into: &hasher)
        hasher.combine(id)
        hasher.combine(raised)
        hasher.combine(space)
    }

    public func field(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let grid = try space.grid(in: frame, halving: true)
        let run = try grid.evolve(
            Self.self, as: id, of: .init(self), by: clock, over: textures, in: frame, into: &graph, raising: (simulation_shallow_role.raised, raised, .rgba32Float),
            reading: [
                (simulation_shallow_role.bed, bed, .r32Float), (simulation_shallow_role.inflow, inflow, .rgba32Float), (simulation_shallow_role.pressure, pressure, .r32Float),
                (simulation_shallow_role.sea, sea, .rgba32Float), (simulation_shallow_role.openness, walls?.inverted, .rgba8Unorm), (simulation_shallow_role.velocity, movement, .rg16Float)
            ]
        ) { step, stream, supplied, _ in
            let record = simulation_shallow_step(domain: grid.domain, cells: grid.counts, water: water, interval: Float(step.seconds))
            return Pass.Plan(unsafe simulation_shallow_plan, record, reading: supplied, stream: stream, step: step.index, library: EffectLibrary.planLibrary)
        }
        let states = try run.state.recorded(in: graph).textures(of: simulation_shallow_role.state, at: run.last)
        return switch reading {
        case .height: grid.field(of: states, share: run.share, lanes: 0..<1, unit: .meter)
        case .velocity: grid.field(of: states, share: run.share, lanes: 1..<3, unit: .meter_per_second)
        case .depth: grid.field(of: states, share: run.share, lanes: 3..<4, unit: .meter)
        }
    }
}
