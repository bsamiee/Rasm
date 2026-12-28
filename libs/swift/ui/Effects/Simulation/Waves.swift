internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import SimulationLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Waves: FieldSource {
    public enum Reading: Hashable, Sendable {
        case height
        case slope
        case rate
    }

    private struct State: Sendable {
        let stream = Pass.Plan.Stream()
        let surfaces: [any MTLTexture]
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

    public var drivers: EffectDriver { EffectDriver([raised, pushed, speedShare, walls].compactMap { field in field?.drivers }).union(.clock) }

    // --- [READING]

    public func field(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let grid = try space.grid(in: frame)
        let (state, last, share) = try evolved(over: grid, of: textures, in: frame, into: &graph)
        let surface = last.states(in: state.surfaces)
        switch reading {
        case .height: return grid.field(of: surface, share: share, lanes: 0..<1, unit: parameter_unit_meter)
        case .slope: return grid.field(of: surface, share: share, lanes: 1..<(grid.cells.z > 1 ? 4 : 3), unit: parameter_unit_one)
        case .rate:
            let motion = state.stream.states(of: simulation_wave_role_state, at: last.index)
            switch (motion.before?.texture, motion.current?.texture) {
            case let (before?, after?): return grid.field(of: (before, after), share: share, lanes: 1..<2, unit: parameter_unit_meter_per_second)
            case (nil, _), (_, nil): throw .unmet(.requiredInput)
            }
        }
    }

    // --- [STEPS]

    private func evolved(
        over grid: SimulationSpace.Grid, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> (state: State, last: SimulationStep, share: Double) {
        let content = try textures.content(for: [raised, pushed, speedShare, walls], in: frame, into: &graph)
        return try textures.session.shared.instance(id).evolve(
            Self.self, for: (space.across, space.down, space.inward), over: grid.extent, clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in
                let state = State(
                    surfaces: try (0..<2).map { _ throws(RenderingError) in
                        try allocator.texture(width: grid.cells.x, height: grid.cells.y, pixelFormat: .rgba16Float, label: "Effects.Waves.Surface", depth: grid.cells.z)
                    })
                try state.stream.allocate(plan(of: .first, on: state, over: grid, reading: [:]), on: allocator.device, reusing: allocator.earlier)
                allocator.track(state.stream.allocations)
                return state
            },
            step: { state, step, graph throws(RenderingError) in
                let followed: [(role: simulation_wave_role, field: Field?, format: MTLPixelFormat)] = [
                    (simulation_wave_role_raised, step.index == 0 ? raised : nil, .r16Float), (simulation_wave_role_forcing, pushed, .r16Float),
                    (simulation_wave_role_speeds, speedShare, .r8Unorm), (simulation_wave_role_openness, walls?.inverted, .rgba8Unorm)
                ]
                let supplied = try grid.volumes(followed, at: step, showing: content, of: textures, in: frame, into: &graph)
                try graph.encode(plan(of: step, on: state, over: grid, reading: supplied))
            })
    }

    private func plan(of step: SimulationStep, on state: State, over grid: SimulationSpace.Grid, reading supplied: [simulation_wave_role: Pass.Plan.Resource?]) -> Pass.Plan {
        var record = simulation_wave_step()
        record.domain = grid.domain
        record.cells = (UInt32(grid.cells.x), UInt32(grid.cells.y), UInt32(grid.cells.z))
        (record.speed, record.damping, record.absorption, record.interval) = (speed, damping, shore, Float(step.seconds))
        return Pass.Plan(
            simulation_waves_plan, record, reading: supplied, writing: [simulation_wave_role_surface: .texture(step.states(in: state.surfaces).after)], stream: state.stream, step: step.index,
            library: .bundle(EffectLibrary.bundle))
    }
}
