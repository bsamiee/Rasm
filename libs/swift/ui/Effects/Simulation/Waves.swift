internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import SimulationLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Waves: FieldSource, Simulated {
    public enum Reading: String, Codable, Hashable, Sendable {
        case height
        case slope
        case rate
    }

    public var speed: Float = 1
    public var damping: Float = 0.2
    public var shore: Float = 0
    public var raised: Field? = nil
    public var pushed: Field? = nil
    public var speedShare: Field? = nil
    public var walls: Field? = nil
    public var space: SimulationSpace = SimulationSpace()
    public var clock: SimulationClock = SimulationClock()
    public var id: Int = 0

    private var followed: [Field] { [raised, pushed, speedShare, walls].compactMap(\.self) }

    public var drivers: EffectDriver { EffectDriver(followed.map(\.drivers)).union(.clock) }

    public func field(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let grid = try space.grid(in: frame)
        let content = try textures.content(for: followed, in: frame, into: &graph)
        let run = try textures.session.shared.instance(id).evolve(
            Self.self, for: space.sides, over: grid.extent, clock: clock, to: frame.context.time, into: &graph,
            making: { allocator throws(RenderingError) in
                try allocator.texture(width: grid.cells.x, height: grid.cells.y, pixelFormat: .rgba16Float, label: "Effects.Waves.Surface", depth: grid.cells.z)
            }, opening: { surface, stream in plan(of: .first, into: surface, on: stream, over: grid) },
            plan: { step, surfaces, stream, graph throws(RenderingError) in
                let supplied = try grid.volumes(
                    [
                        (simulation_wave_role_raised, step.index == 0 ? raised : nil, .r16Float), (simulation_wave_role_forcing, pushed, .r16Float),
                        (simulation_wave_role_speeds, speedShare, .r8Unorm), (simulation_wave_role_openness, walls?.inverted, .rgba8Unorm)
                    ], at: step, showing: content, of: textures, in: frame, into: &graph)
                return plan(of: step, into: surfaces.after, on: stream, over: grid, reading: supplied)
            })
        return switch reading {
        case .height: grid.field(of: run.pair, share: run.share, lanes: 0..<1, unit: parameter_unit_meter)
        case .slope: grid.field(of: run.pair, share: run.share, lanes: 1..<(grid.cells.z > 1 ? 4 : 3), unit: parameter_unit_one)
        case .rate: grid.field(of: try run.states(of: simulation_wave_role_state), share: run.share, lanes: 1..<2, unit: parameter_unit_meter_per_second)
        }
    }

    private func plan(
        of step: SimulationStep, into surface: any MTLTexture, on stream: Pass.Plan.Stream, over grid: SimulationSpace.Grid, reading supplied: [simulation_wave_role: Pass.Plan.Resource?] = [:]
    ) -> Pass.Plan {
        let record = simulation_wave_step(domain: grid.domain, cells: grid.counts, speed: speed, damping: damping, absorption: shore, interval: Float(step.seconds))
        return Pass.Plan(
            unsafe simulation_waves_plan, record, reading: supplied, writing: [simulation_wave_role_surface: .texture(surface)], stream: stream, step: step.index,
            library: .bundle(EffectLibrary.bundle))
    }
}
