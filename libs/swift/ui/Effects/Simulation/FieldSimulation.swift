internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct LiquifyStroke: BitwiseCopyable, Equatable, Sendable {
    public let center: SIMD2<Float>
    public let translation: SIMD2<Float>
    public let radius: Float
    public let radialStrength: Float
    public let rotation: Float
    public let falloff: Float

    public init(center: SIMD2<Float>, radius: Float, translation: SIMD2<Float> = .zero, radialStrength: Float = 0, rotation: Float = 0, falloff: Float = 2) {
        self.center = center
        self.translation = translation
        self.radius = radius
        self.radialStrength = radialStrength
        self.rotation = rotation
        self.falloff = falloff
    }

    fileprivate var record: LiquifyRecord { LiquifyRecord(center: center, travel: translation, radius: radius, pressure: radialStrength, turn: rotation, falloff: falloff) }

    fileprivate var isValid: Bool {
        center.x.isFinite && center.y.isFinite && translation.x.isFinite && translation.y.isFinite && radius.isFinite && radius > 0 && radialStrength.isFinite && rotation.isFinite && falloff.isFinite
            && falloff >= 1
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
        public var lightDirection: SIMD2<Float>
        public var lightReach: Float
        public var shadowDepth: Float
        public var sourceHeight: Float

        public init(
            damping: Float = 0.3, dissipation: Float = 0.4, buoyancy: Float = 0, swirl: Float = 0, pressureIterations: Int = 16, lightDirection: SIMD2<Float> = SIMD2(-0.5, -1),
            lightReach: Float = 0.025, shadowDepth: Float = 0.5, sourceHeight: Float = 1
        ) {
            self.damping = damping
            self.dissipation = dissipation
            self.buoyancy = buoyancy
            self.swirl = swirl
            self.pressureIterations = pressureIterations
            self.lightDirection = lightDirection
            self.lightReach = lightReach
            self.shadowDepth = shadowDepth
            self.sourceHeight = sourceHeight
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
        _ fluid: Fluid, deltaTime: Float, force: any MTLTexture, injection: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph,
        obstacles: Coverage? = nil, obstacleImage: (any MTLTexture)? = nil, context: EffectContext = .idle
    ) throws(RenderingError) {
        try destination.validateField(inputs: [force, injection], device: graph.commandQueue.device)
        let settings = [deltaTime, fluid.damping, fluid.dissipation, fluid.lightReach, fluid.shadowDepth, fluid.sourceHeight]
        try RenderingError.require(
            settings.allSatisfy { $0.isFinite && $0 >= 0 } && [fluid.buoyancy, fluid.swirl, fluid.lightDirection.x, fluid.lightDirection.y].allSatisfy(\.isFinite) && fluid.pressureIterations > 0
                && fluid.sourceHeight <= 1, .parameters)
        let mask = try blocked(by: obstacles, image: obstacleImage, over: injection, in: context, session: session.instance(ObjectIdentifier(Fluid.self)), into: &graph)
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
        let extent = SIMD2(Float(destination.width), Float(destination.height))
        let light = simd_length_squared(fluid.lightDirection) > 0 ? simd_normalize(fluid.lightDirection) * (fluid.lightReach * min(extent.x, extent.y)) : .zero
        let lighting = SIMD4(light.x, light.y, fluid.shadowDepth, fluid.sourceHeight * extent.y)
        let initialization = [velocity, pressure, dye].map { texture in EffectLibrary.seed("field_zero", arguments: field.seeds, textures: [texture]) }
        let vorticity = swirls ? [EffectLibrary.pass("field_fluid_vorticity", textures: [divergence, velocity])] : []
        let sweeps = relaxations(sweeps: fluid.pressureIterations, over: max(destination.width, destination.height)).enumerated().map { half, relaxation in
            EffectLibrary.pass(
                "field_fluid_pressure", textures: [pressure, divergence, mask], buffers: [.value(SIMD2(Float(half % 2), relaxation))],
                grid: .threads(MTLSize(width: (destination.width * destination.height + 1 - half % 2) / 2, height: 1, depth: 1)))
        }
        let passes =
            initialization + vorticity + [
                EffectLibrary.pass(
                    "field_fluid_velocity", textures: [advected, velocity, force, dye, swirls ? divergence : nil, mask],
                    buffers: [.value(deltaTime), .value(exp(-fluid.damping * deltaTime)), .value(forces)], constants: [0: .bool(swirls)]),
                EffectLibrary.pass("field_fluid_divergence", textures: [divergence, advected])
            ] + sweeps + [
                EffectLibrary.pass("field_fluid_project", textures: [velocity, advected, pressure, mask]),
                EffectLibrary.pass("field_fluid_dust_predict", textures: [predictor, dye, velocity, mask], buffers: [.value(deltaTime)]),
                EffectLibrary.pass(
                    "field_fluid_dust", textures: [destination, nextDye, dye, velocity, injection, predictor, mask],
                    buffers: [.value(deltaTime), .value(exp(-fluid.dissipation * deltaTime)), .value(lighting)])
            ]
        try EffectLibrary.encode(passes, into: &graph, retiring: field.seeds, preserving: [(nextDye, dye)])
    }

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
            EffectLibrary.seed("field_zero", arguments: field.seeds, textures: [held]),
            EffectLibrary.pass(
                "field_liquify_render", textures: [destination, displaced, held, source], buffers: [.array(strokes.isEmpty ? [LiquifyRecord()] : strokes.map(\.record)), .value(UInt32(strokes.count))])
        ]
        try EffectLibrary.encode(passes, into: &graph, retiring: field.seeds, preserving: [(displaced, held)])
    }

    // --- [WAVE]

    public static func wave(
        _ wave: Wave, deltaTime: Float, initialElevation: any MTLTexture, forcing: any MTLTexture, gradient: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph,
        obstacles: Coverage? = nil, obstacleImage: (any MTLTexture)? = nil, context: EffectContext = .idle
    ) throws(RenderingError) {
        try gradient.validateField(inputs: [initialElevation, forcing], device: graph.commandQueue.device, formats: [.rg16Float, .rg32Float, .rgba16Float, .rgba32Float])
        try RenderingError.require(
            wave.speed.isFinite && wave.speed >= 0 && wave.damping.isFinite && wave.gradientStrength.isFinite && wave.maximumSubsteps > 0 && deltaTime.isFinite && deltaTime >= 0, .parameters)
        let mask = try blocked(by: obstacles, image: obstacleImage, over: initialElevation, in: context, session: session.instance(ObjectIdentifier(Wave.self)), into: &graph)
        let field = try stored(Wave.self, at: gradient, formats: [.rg32Float, .rg32Float], session: session, in: graph)
        let levels = field.textures
        let side = Float(min(gradient.width, gradient.height))
        let speed = wave.speed * side
        let stable = 0.7 / max(speed, .leastNormalMagnitude)
        let substeps = Int(min(max(1, (deltaTime / stable).rounded(.up)), Float(min(wave.maximumSubsteps, 1 << 20))))
        let stepDelta = min(deltaTime / Float(substeps), stable)
        let inputs: [Pass.Argument] = [.value(SIMD3(stepDelta, stepDelta * speed * speed, exp(-max(0, wave.damping) * stepDelta)))]
        let seed = EffectLibrary.seed("field_wave_seed", arguments: field.seeds, textures: [levels[0], initialElevation, mask])
        let integrate = (0..<substeps).map { n in EffectLibrary.pass("field_wave_equation", textures: [levels[(n + 1) % 2], levels[n % 2], forcing, mask], buffers: inputs) }
        let latest = levels[substeps % 2]
        let preserve = substeps.isMultiple(of: 2) ? [] : [(latest, levels[0])]
        let resolve = EffectLibrary.pass("field_wave_gradient", textures: [gradient, latest, mask], buffers: [.value(0.5 * wave.gradientStrength)])
        try EffectLibrary.encode([seed] + integrate + [resolve], into: &graph, retiring: field.seeds, preserving: preserve)
    }

    // --- [STATE]

    private static func blocked(
        by coverage: Coverage?, image: (any MTLTexture)?, over source: any MTLTexture, in context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> (any MTLTexture)? {
        switch coverage {
        case .constant(0)?, nil: return nil
        case let coverage?:
            let width = source.width
            let height = source.height
            let mask = try session.resources(of: Coverage.self, for: (width, height), in: graph) { () throws(RenderingError) in
                try session.makeTexture(width: width, height: height, pixelFormat: .r16Float, label: "Simulation.Obstacles")
            }
            try coverage.encode(source: source, image: image, destination: mask, context: context, budget: .full, into: &graph)
            return mask
        }
    }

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
