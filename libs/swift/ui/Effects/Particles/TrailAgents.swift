internal import CoreGraphics
internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct TrailAgents: Equatable, Sendable {
    private struct State: Sendable {
        let agents: any MTLBuffer
        let deposits: any MTLBuffer
        let trails: [any MTLTexture]
    }

    public var count: Int
    public var seed: UInt32 = 0
    public var sensorDistance: Float = 8.0 / 1080
    public var sensorAngle: Float = .pi / 4
    public var turnRate: Float = 12
    public var speed: Float = 48.0 / 1080
    public var foodWeight: Float = 1
    public var depositRate: Float = 10
    public var decay: Float = 0.6
    public var diffusion: Float = 7
    public var diffusionRadius: Float = 1.0 / 1080
    public var starts: Scatter? = Scatter(spacing: 0.24, size: 0.018, density: 0.6, evenness: 0.2, levels: 2, growth: 0.65)
    public var angularDiffusion: Float = 0
    public var clock: SimulationClock = .init()

    public func encode(
        food: any MTLTexture, destination: any MTLTexture, ink: SIMD4<Float>, session: ComputeEffectSession, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) {
        let width = destination.width
        let height = destination.height
        let device = graph.commandQueue.device
        try destination.requireExtent(of: [food])
        try RenderingError.require(starts?.pictures(in: CGSize(width: width, height: height)).isEmpty != false, .requiredInput)
        let scalar = [sensorDistance, sensorAngle, turnRate, angularDiffusion, speed, foodWeight, depositRate, decay, diffusion, diffusionRadius]
        try RenderingError.require(
            1...min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<SIMD4<Float>>.stride) ~= count && width * height <= Int(UInt32.max)
                && scalar.allSatisfy { value in value.isFinite && value >= 0 }, .parameters)
        let (state, last, isAdvanced) = try session.evolve(
            Self.self, for: (width, height, count, seed, starts), clock: clock, in: frame, into: &graph,
            make: { allocator throws(RenderingError) in
                State(
                    agents: try allocator.buffer(of: SIMD4<Float>.self, count: count, label: "Trails.Agents"),
                    deposits: try allocator.buffer(of: UInt32.self, count: width * height, label: "Trails.Deposits"),
                    trails: try (0..<2).map { _ throws(RenderingError) in try allocator.texture(width: width, height: height, pixelFormat: .r32Float, label: "Trails.History") })
            },
            step: { state, step, graph throws(RenderingError) in
                try EffectLibrary.encode(passes(of: step, on: state, food: food, destination: destination, ink: ink), into: &graph, label: "Effects.TrailAgents")
            })
        switch isAdvanced && last.index > 0 {
        case true: ()
        case false:
            let present = Self.spread(from: last.index, on: state, into: destination, relaxation: SIMD3(1, 0, 0), ink: ink)
            try EffectLibrary.encode([Self.cleared(state.deposits), present], into: &graph, label: "Effects.TrailAgents")
        }
    }

    private static func cleared(_ deposits: any MTLBuffer) -> Pass { Pass.fill(deposits, range: 0..<deposits.length, value: 0) }

    private static func spread(from index: Int, on state: State, into destination: any MTLTexture, relaxation: SIMD3<Float>, ink: SIMD4<Float>) -> Pass {
        EffectLibrary.pass(
            "trail_agents_diffuse", textures: [destination, state.trails[(index + 1) % 2], state.trails[index % 2]], buffers: [.buffer(state.deposits), .value(relaxation), .value(ink)])
    }

    private func passes(of step: SimulationStep, on state: State, food: any MTLTexture, destination: any MTLTexture, ink: SIMD4<Float>) throws(RenderingError) -> [Pass] {
        let points = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
        switch step.index {
        case 0:
            return [
                EffectLibrary.pass(
                    "trail_agents_seed", textures: [food], buffers: [.buffer(state.agents), .value(seed), .value(starts?.record(at: step.time) ?? shader_scatter())], grid: points),
                EffectLibrary.pass("field_zero", textures: [state.trails[0]])
            ]
        default:
            let side = Double(min(destination.width, destination.height))
            let sensing = SIMD4(Float(Double(sensorDistance) * side), sensorAngle, Float(Double(turnRate) * step.seconds), foodWeight)
            let maximumDeposit = Float(min(Int(UInt32.max) / count, 1 << (Float.significandBitCount + 1)))
            let angularStep = Float((6 * Double(angularDiffusion) * step.seconds).squareRoot())
            let motion = SIMD4(Float(Double(speed) * side * step.seconds), Float(min(Double(depositRate) * step.seconds, Double(maximumDeposit))), maximumDeposit, angularStep)
            let relaxation = SIMD3(Float(exp(-Double(decay) * step.seconds)), Float(-expm1(-Double(diffusion) * step.seconds)), Float(Double(diffusionRadius) * side))
            try RenderingError.require(sensing.x.isFinite && sensing.z.isFinite && motion.x.isFinite && angularStep.isFinite && relaxation.z.isFinite, .parameters)
            let key = SIMD2(seed, UInt32(truncatingIfNeeded: step.index))
            return [
                Self.cleared(state.deposits),
                EffectLibrary.pass(
                    "trail_agents", textures: [state.trails[(step.index - 1) % 2], food],
                    buffers: [.buffer(state.agents), .buffer(state.deposits), .value(sensing), .value(motion), .value(key)], grid: points),
                Self.spread(from: step.index - 1, on: state, into: destination, relaxation: relaxation, ink: ink)
            ]
        }
    }
}
