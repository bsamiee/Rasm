internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [MODELS] --------------------------------------------------------------------------

public struct LiquifyStroke: Equatable, Sendable {
    public let center: SIMD2<Float>
    public let translation: SIMD2<Float>
    public let radius: Float
    public let radialStrength: Float
    public let rotation: Float

    public init(center: SIMD2<Float>, radius: Float, translation: SIMD2<Float> = .zero, radialStrength: Float = 0, rotation: Float = 0) {
        self.center = center
        self.translation = translation
        self.radius = radius
        self.radialStrength = radialStrength
        self.rotation = rotation
    }

    fileprivate var isValid: Bool {
        center.x.isFinite && center.y.isFinite && translation.x.isFinite && translation.y.isFinite && radius.isFinite && radius > 0 && radialStrength.isFinite && rotation.isFinite
    }
}

public enum FieldSimulation: Sendable {
    // --- [CONFIGURATION]

    public struct Fluid: Equatable, Sendable {
        public var damping: Float
        public var dissipation: Float
        public var buoyancy: Float
        public var swirl: Float
        public var pressureIterations: Int

        public init(damping: Float = 0.3, dissipation: Float = 0.4, buoyancy: Float = 0, swirl: Float = 0, pressureIterations: Int = 16) {
            self.damping = damping
            self.dissipation = dissipation
            self.buoyancy = buoyancy
            self.swirl = swirl
            self.pressureIterations = pressureIterations
        }
    }

    public struct Wave: Equatable, Sendable {
        public var speed: Float
        public var damping: Float
        public var gradientStrength: Float
        public var maximumSubsteps: Int

        public init(speed: Float, damping: Float = 0.2, gradientStrength: Float = 1, maximumSubsteps: Int = 32) {
            self.speed = speed
            self.damping = damping
            self.gradientStrength = gradientStrength
            self.maximumSubsteps = maximumSubsteps
        }
    }

    private struct PersistentField: Sendable {
        let seeds: any MTLBuffer
        let textures: [any MTLTexture]
    }

    // --- [FLUID]

    public static func fluid(
        _ fluid: Fluid, deltaTime: Float, force: any MTLTexture, injection: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateField(inputs: [force, injection], device: graph.commandQueue.device)
        try RenderingError.require(
            deltaTime.isFinite && deltaTime >= 0 && fluid.damping.isFinite && fluid.dissipation.isFinite && fluid.buoyancy.isFinite && fluid.swirl.isFinite && fluid.pressureIterations > 0, .parameters
        )
        let field = try stored(Fluid.self, at: destination, formats: [.rg32Float, .rg32Float, .r32Float, .r32Float, .rgba16Float, .rgba16Float, .rgba16Float], session: session, in: graph)
        let velocity = field.textures[0]
        let advected = field.textures[1]
        let divergence = field.textures[2]
        let pressure = field.textures[3]
        let dye = field.textures[4]
        let predictor = field.textures[5]
        let nextDye = field.textures[6]
        let forces = SIMD2(fluid.buoyancy, fluid.swirl)
        let swirls = fluid.swirl != 0
        let initialization = [velocity, pressure, dye].map { texture in EffectLibrary.seed("field_zero", textures: [texture], arguments: field.seeds) }
        let vorticity = swirls ? [EffectLibrary.pass("field_fluid_vorticity", textures: [divergence, velocity])] : []
        let sweeps = relaxations(sweeps: fluid.pressureIterations, over: max(destination.width, destination.height)).enumerated().map { half, relaxation in
            EffectLibrary.pass(
                "field_fluid_pressure", textures: [pressure, divergence], buffers: [.value(SIMD2(Float(half % 2), relaxation))],
                grid: .threads(MTLSize(width: (destination.width + 1) / 2, height: destination.height, depth: 1)))
        }
        let passes =
            initialization + vorticity + [
                EffectLibrary.pass(
                    "field_fluid_velocity", textures: [advected, velocity, force, dye] + (swirls ? [divergence] : []), buffers: [.value(deltaTime), .value(fluid.damping), .value(forces)],
                    constants: [0: .bool(swirls)]), EffectLibrary.pass("field_fluid_divergence", textures: [divergence, advected])
            ] + sweeps + [
                EffectLibrary.pass("field_fluid_project", textures: [velocity, advected, pressure]),
                EffectLibrary.pass("field_fluid_dust_predict", textures: [predictor, dye, velocity], buffers: [.value(deltaTime)]),
                EffectLibrary.pass("field_fluid_dust", textures: [destination, nextDye, dye, velocity, injection, predictor], buffers: [.value(deltaTime), .value(fluid.dissipation)])
            ]
        try EffectLibrary.encode(passes, into: &graph, retiring: field.seeds, preserving: [(nextDye, dye)])
    }

    /// Chebyshev over-relaxation per red-black half sweep, bounded to the wavelengths the sweeps can reach
    private static func relaxations(sweeps: Int, over extent: Int) -> [Float] {
        let halves = 2 * sweeps
        let radius = min(cos(.pi / Float(extent + 1)), 1 / cosh(3 / Float(halves)))
        let squared = radius * radius
        return Array(sequence(first: (half: 1, factor: Float(1))) { step in (step.half + 1, 1 / (1 - squared * step.factor / (step.half == 1 ? 2 : 4))) }.prefix(halves).map(\.factor))
    }

    // --- [LIQUIFY]

    public static func liquify(_ strokes: [LiquifyStroke], source: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) {
        try destination.validateField(inputs: [source], device: graph.commandQueue.device)
        try RenderingError.require(strokes.allSatisfy(\.isValid), .parameters)
        let field = try stored(LiquifyStroke.self, at: destination, formats: [.rg32Float, .rg32Float], session: session, in: graph)
        let held = field.textures[0]
        let displaced = field.textures[1]
        let passes = [
            EffectLibrary.seed("field_zero", textures: [held], arguments: field.seeds),
            EffectLibrary.pass(
                "field_liquify_render", textures: [destination, displaced, held, source],
                buffers: [.array(strokes.isEmpty ? [LiquifyStroke(center: .zero, radius: 1)] : strokes), .value(UInt32(strokes.count))])
        ]
        try EffectLibrary.encode(passes, into: &graph, retiring: field.seeds, preserving: [(displaced, held)])
    }

    // --- [WAVE]

    public static func wave(
        _ wave: Wave, deltaTime: Float, initialElevation: any MTLTexture, forcing: any MTLTexture, gradient: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try gradient.validateField(inputs: [initialElevation, forcing], device: graph.commandQueue.device, formats: [.rg16Float, .rg32Float, .rgba16Float, .rgba32Float])
        try RenderingError.require(
            wave.speed.isFinite && wave.speed >= 0 && wave.damping.isFinite && wave.gradientStrength.isFinite && wave.maximumSubsteps > 0 && deltaTime.isFinite && deltaTime >= 0, .parameters)
        let field = try stored(Wave.self, at: gradient, formats: [.rg32Float, .rg32Float], session: session, in: graph)
        let levels = field.textures
        let substeps = Int(min(max(1, (deltaTime * wave.speed / 0.7).rounded(.up)), Float(min(wave.maximumSubsteps, 1 << 20))))
        let stepDelta = deltaTime / Float(substeps)
        let inputs: [Pass.Argument] = [.value(wave.speed), .value(stepDelta), .value(wave.damping)]
        let seed = EffectLibrary.seed("field_wave_seed", textures: [levels[0], initialElevation], arguments: field.seeds)
        let integrate = (0..<substeps).map { n in EffectLibrary.pass("field_wave_equation", textures: [levels[(n + 1) % 2], levels[n % 2], forcing], buffers: inputs) }
        let latest = levels[substeps % 2]
        let preserve = substeps.isMultiple(of: 2) ? [] : [(latest, levels[0])]
        let resolve = EffectLibrary.pass("field_wave_gradient", textures: [gradient, latest], buffers: [.value(wave.gradientStrength)])
        try EffectLibrary.encode([seed] + integrate + [resolve], into: &graph, retiring: field.seeds, preserving: preserve)
    }

    // --- [STATE]

    private static func stored(
        _ identity: Any.Type, at texture: any MTLTexture, formats: [MTLPixelFormat], session: ComputeEffectSession, in graph: borrowing PassGraph
    ) throws(RenderingError) -> PersistentField {
        let width = texture.width
        let height = texture.height
        return try session.resources(of: identity, for: (width, height), in: graph) { () throws(RenderingError) in
            let label = String(describing: identity)
            let seeds = try session.seedArguments(MTLSize(width: width, height: height, depth: 1), label: label)
            let textures = try formats.map { format throws(RenderingError) in try session.makeTexture(width: width, height: height, pixelFormat: format, label: label) }
            return PersistentField(seeds: seeds, textures: textures)
        }
    }
}
