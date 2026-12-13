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
    ) throws(MetalPipelineError) {
        try destination.validateField(inputs: [force, injection], device: graph.commandQueue.device)
        try PassGraph.require(
            deltaTime.isFinite && deltaTime >= 0 && fluid.damping.isFinite && fluid.dissipation.isFinite && fluid.buoyancy.isFinite && fluid.swirl.isFinite && fluid.pressureIterations > 0,
            subject: "Fluid")
        let field = try stored(Fluid.self, at: destination, formats: [.rg32Float, .rg32Float, .r32Float, .r32Float, .r32Float, .rgba16Float, .rgba16Float, .rgba16Float], session: session, in: graph)
        let velocity = field.textures[0]
        let advected = field.textures[1]
        let divergence = field.textures[2]
        let pressure = Array(field.textures[3...4])
        let dye = field.textures[5]
        let predictor = field.textures[6]
        let nextDye = field.textures[7]
        let flag = BufferBinding.buffer(field.initialized)
        let delta = try graph.scratch.allocate(deltaTime).binding
        let damping = try graph.scratch.allocate(fluid.damping).binding
        let dissipation = try graph.scratch.allocate(fluid.dissipation).binding
        let forces = try graph.scratch.allocate(SIMD2(fluid.buoyancy, fluid.swirl)).binding
        let initialization = [velocity, pressure[0], dye].map { texture in ProceduralDispatch("field_zero", output: texture, buffers: [flag], reads: [field.initialized]) }
        let solved = (0..<fluid.pressureIterations).map { iteration in ProceduralDispatch("field_fluid_pressure", output: pressure[(iteration + 1) % 2], inputs: [pressure[iteration % 2], divergence])
        }
        let pressureUsed = pressure[fluid.pressureIterations % 2]
        let holdPressure = fluid.pressureIterations.isMultiple(of: 2) ? [] : [(pressureUsed, pressure[0])]
        let passes =
            initialization + [
                ProceduralDispatch("field_fluid_velocity", output: advected, inputs: [velocity, force, dye], buffers: [delta, damping, forces]),
                ProceduralDispatch("field_fluid_divergence", output: divergence, inputs: [advected])
            ] + solved + [
                ProceduralDispatch("field_fluid_project", output: velocity, inputs: [advected, pressureUsed]),
                ProceduralDispatch("field_fluid_dust_predict", output: predictor, inputs: [dye, velocity], buffers: [delta]),
                ProceduralDispatch("field_fluid_dust", output: nextDye, inputs: [dye, velocity, injection, predictor], buffers: [delta, dissipation]),
                ProceduralDispatch("field_copy", output: destination, inputs: [nextDye])
            ]
        try ProceduralDispatch.encode(passes, into: &graph, marking: field.initialized, preserving: [(nextDye, dye)] + holdPressure)
    }

    // --- [LIQUIFY]

    public static func liquify(_ strokes: [LiquifyStroke], source: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph) throws(MetalPipelineError) {
        try destination.validateField(inputs: [source], device: graph.commandQueue.device)
        try PassGraph.require(strokes.allSatisfy(\.isValid), subject: "Liquify")
        let field = try stored(LiquifyStroke.self, at: destination, formats: [.rg32Float, .rg32Float], session: session, in: graph)
        let maps = field.textures
        let steps = try strokes.enumerated().map { index, stroke throws(MetalPipelineError) in
            let center = try graph.scratch.allocate(stroke.center).binding
            let translation = try graph.scratch.allocate(stroke.translation).binding
            let radius = try graph.scratch.allocate(stroke.radius).binding
            let strength = try graph.scratch.allocate(stroke.radialStrength).binding
            let rotation = try graph.scratch.allocate(stroke.rotation).binding
            return ProceduralDispatch("field_liquify", output: maps[(index + 1) % 2], inputs: [maps[index % 2]], buffers: [center, translation, radius, strength, rotation])
        }
        let displacement = maps[strokes.count % 2]
        let preserve = strokes.count.isMultiple(of: 2) ? [] : [(displacement, maps[0])]
        let passes =
            [ProceduralDispatch("field_zero", output: maps[0], buffers: [.buffer(field.initialized)], reads: [field.initialized])] + steps + [
                ProceduralDispatch("field_liquify_render", output: destination, inputs: [source, displacement])
            ]
        try ProceduralDispatch.encode(passes, into: &graph, marking: field.initialized, preserving: preserve)
    }

    // --- [WAVE]

    public static func wave(
        _ wave: Wave, deltaTime: Float, initialElevation: any MTLTexture, forcing: any MTLTexture, gradient: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(MetalPipelineError) {
        try gradient.validateField(inputs: [initialElevation, forcing], device: graph.commandQueue.device, formats: [.rg16Float, .rg32Float, .rgba16Float, .rgba32Float])
        try PassGraph.require(
            wave.speed.isFinite && wave.speed >= 0 && wave.damping.isFinite && wave.gradientStrength.isFinite && wave.maximumSubsteps > 0 && deltaTime.isFinite && deltaTime >= 0, subject: "Wave")
        let field = try stored(Wave.self, at: gradient, formats: [.rg32Float, .rg32Float], session: session, in: graph)
        let levels = field.textures
        let substeps = Int(min(max(1, (deltaTime * wave.speed / 0.7).rounded(.up)), Float(min(wave.maximumSubsteps, 1 << 20))))
        let speed = try graph.scratch.allocate(wave.speed).binding
        let delta = try graph.scratch.allocate(deltaTime / Float(substeps)).binding
        let damping = try graph.scratch.allocate(wave.damping).binding
        let strength = try graph.scratch.allocate(wave.gradientStrength).binding
        let inputs = [speed, delta, damping]
        let seed = ProceduralDispatch("field_wave_seed", output: levels[0], inputs: [initialElevation], buffers: [.buffer(field.initialized)], reads: [field.initialized])
        let integrate = (0..<substeps).map { n in ProceduralDispatch("field_wave_equation", output: levels[(n + 1) % 2], inputs: [levels[n % 2], forcing], buffers: inputs) }
        let latest = levels[substeps % 2]
        let preserve = substeps.isMultiple(of: 2) ? [] : [(latest, levels[0])]
        let resolve = ProceduralDispatch("field_wave_gradient", output: gradient, inputs: [latest], buffers: [strength])
        try ProceduralDispatch.encode([seed] + integrate + [resolve], into: &graph, marking: field.initialized, preserving: preserve)
    }

    // --- [STATE]

    private static func stored(
        _ identity: Any.Type, at texture: any MTLTexture, formats: [MTLPixelFormat], session: ComputeEffectSession, in graph: borrowing PassGraph
    ) throws(MetalPipelineError) -> PersistentField {
        let width = texture.width
        let height = texture.height
        return try session.resources(of: identity, for: (width, height), in: graph) { () throws(MetalPipelineError) in
            let label = String(describing: identity)
            let marker = try session.initializationMarker(label: label)
            let textures = try formats.map { format throws(MetalPipelineError) in try session.makeTexture(width: width, height: height, pixelFormat: format, label: label) }
            return PersistentField(initialized: marker, textures: textures)
        }
    }
}
