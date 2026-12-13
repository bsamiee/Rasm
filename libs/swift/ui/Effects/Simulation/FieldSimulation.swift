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

        public init(damping: Float = 0.3, dissipation: Float = 0.4, buoyancy: Float = 0, swirl: Float = 0, pressureIterations: Int = 80) {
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
        let initialized: any MTLBuffer
        let textures: [any MTLTexture]
    }

    // --- [FLUID]

    public static func fluid(
        _ fluid: Fluid, deltaTime: Float, force: any MTLTexture, injection: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.validateField(inputs: [force, injection], device: graph.commandQueue.device)
        try RenderingError.require(
            deltaTime.isFinite && deltaTime >= 0 && fluid.damping.isFinite && fluid.dissipation.isFinite && fluid.buoyancy.isFinite && fluid.swirl.isFinite && fluid.pressureIterations > 0, .parameters)
        let field = try stored(Fluid.self, at: destination, formats: [.rg32Float, .rg32Float, .r32Float, .r32Float, .r32Float, .rgba16Float, .rgba16Float, .rgba16Float], session: session, in: graph)
        let velocity = field.textures[0]
        let advected = field.textures[1]
        let divergence = field.textures[2]
        let pressure = Array(field.textures[3...4])
        let dye = field.textures[5]
        let predictor = field.textures[6]
        let nextDye = field.textures[7]
        let forces = SIMD2(fluid.buoyancy, fluid.swirl)
        let initialization = [velocity, pressure[0], dye].map { texture in EffectLibrary.pass("field_zero", textures: [texture], buffers: [.buffer(field.initialized)]) }
        let solved = (0..<fluid.pressureIterations).map { iteration in
            EffectLibrary.pass("field_fluid_pressure", textures: [pressure[(iteration + 1) % 2], pressure[iteration % 2], divergence])
        }
        let pressureUsed = pressure[fluid.pressureIterations % 2]
        let holdPressure = fluid.pressureIterations.isMultiple(of: 2) ? [] : [(pressureUsed, pressure[0])]
        let passes =
            initialization + [
                EffectLibrary.pass("field_fluid_velocity", textures: [advected, velocity, force, dye], buffers: [.value(deltaTime), .value(fluid.damping), .value(forces)]),
                EffectLibrary.pass("field_fluid_divergence", textures: [divergence, advected])
            ] + solved + [
                EffectLibrary.pass("field_fluid_project", textures: [velocity, advected, pressureUsed]),
                EffectLibrary.pass("field_fluid_dust_predict", textures: [predictor, dye, velocity], buffers: [.value(deltaTime)]),
                EffectLibrary.pass("field_fluid_dust", textures: [nextDye, dye, velocity, injection, predictor], buffers: [.value(deltaTime), .value(fluid.dissipation)]),
                EffectLibrary.pass("field_copy", textures: [destination, nextDye])
            ]
        try EffectLibrary.encode(passes, into: &graph, marking: field.initialized, preserving: [(nextDye, dye)] + holdPressure)
    }

    // --- [LIQUIFY]

    public static func liquify(_ strokes: [LiquifyStroke], source: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) {
        try destination.validateField(inputs: [source], device: graph.commandQueue.device)
        try RenderingError.require(strokes.allSatisfy(\.isValid), .parameters)
        let field = try stored(LiquifyStroke.self, at: destination, formats: [.rg32Float, .rg32Float], session: session, in: graph)
        let maps = field.textures
        let steps = strokes.enumerated().map { index, stroke in
            EffectLibrary.pass(
                "field_liquify", textures: [maps[(index + 1) % 2], maps[index % 2]],
                buffers: [.value(stroke.center), .value(stroke.translation), .value(stroke.radius), .value(stroke.radialStrength), .value(stroke.rotation)])
        }
        let displacement = maps[strokes.count % 2]
        let preserve = strokes.count.isMultiple(of: 2) ? [] : [(displacement, maps[0])]
        let passes =
            [EffectLibrary.pass("field_zero", textures: [maps[0]], buffers: [.buffer(field.initialized)])] + steps + [
                EffectLibrary.pass("field_liquify_render", textures: [destination, source, displacement])
            ]
        try EffectLibrary.encode(passes, into: &graph, marking: field.initialized, preserving: preserve)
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
        let seed = EffectLibrary.pass("field_wave_seed", textures: [levels[0], initialElevation], buffers: [.buffer(field.initialized)])
        let integrate = (0..<substeps).map { n in EffectLibrary.pass("field_wave_equation", textures: [levels[(n + 1) % 2], levels[n % 2], forcing], buffers: inputs) }
        let latest = levels[substeps % 2]
        let preserve = substeps.isMultiple(of: 2) ? [] : [(latest, levels[0])]
        let resolve = EffectLibrary.pass("field_wave_gradient", textures: [gradient, latest], buffers: [.value(wave.gradientStrength)])
        try EffectLibrary.encode([seed] + integrate + [resolve], into: &graph, marking: field.initialized, preserving: preserve)
    }

    // --- [STATE]

    private static func stored(
        _ identity: Any.Type, at texture: any MTLTexture, formats: [MTLPixelFormat], session: ComputeEffectSession, in graph: borrowing PassGraph
    ) throws(RenderingError) -> PersistentField {
        let width = texture.width
        let height = texture.height
        return try session.resources(of: identity, for: (width, height), in: graph) { () throws(RenderingError) in
            let label = String(describing: identity)
            let marker = try session.initializationMarker(label: label)
            let textures = try formats.map { format throws(RenderingError) in try session.makeTexture(width: width, height: height, pixelFormat: format, label: label) }
            return PersistentField(initialized: marker, textures: textures)
        }
    }
}
