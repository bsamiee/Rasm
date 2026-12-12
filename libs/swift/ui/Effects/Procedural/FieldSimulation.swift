public import Encoding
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
    ) throws(DomainError<MetalPipelineReason>) {
        try destination.validateField(inputs: [force, injection], device: graph.commandQueue.device)
        try requireProcedural(
            deltaTime.isFinite && deltaTime >= 0 && fluid.damping.isFinite && fluid.dissipation.isFinite && fluid.buoyancy.isFinite && fluid.swirl.isFinite && fluid.pressureIterations > 0,
            subject: "Fluid")
        let field = try stored(
            Fluid.self, at: destination, formats: [.rg32Float, .rg32Float, .r32Float, .r32Float, .r32Float, .rgba16Float, .rgba16Float, .rgba16Float], session: session, queue: graph.commandQueue)
        let velocity = field.textures[0]
        let advected = field.textures[1]
        let divergence = field.textures[2]
        let pressure = Array(field.textures[3...4])
        let dye = field.textures[5]
        let predictor = field.textures[6]
        let nextDye = field.textures[7]
        let flag = BufferBinding.buffer(field.initialized)
        let delta = try BufferBinding.address(graph.scratch.allocate(deltaTime).gpuAddress)
        let damping = try BufferBinding.address(graph.scratch.allocate(fluid.damping).gpuAddress)
        let dissipation = try BufferBinding.address(graph.scratch.allocate(fluid.dissipation).gpuAddress)
        let forces = try BufferBinding.address(graph.scratch.allocate(SIMD2(fluid.buoyancy, fluid.swirl)).gpuAddress)
        let initialization = [velocity, pressure[0], dye].map { texture in ProceduralDispatch("field_zero", output: texture, buffers: [flag], reads: [field.initialized]) }
        let solved = (0..<fluid.pressureIterations).map { iteration in ProceduralDispatch("field_fluid_pressure", output: pressure[(iteration + 1) % 2], inputs: [pressure[iteration % 2], divergence])
        }
        let pressureUsed = pressure[fluid.pressureIterations % 2]
        let holdPressure = fluid.pressureIterations.isMultiple(of: 2) ? [] : [ProceduralDispatch("field_copy", output: pressure[0], inputs: [pressureUsed])]
        let passes =
            initialization + [
                ProceduralDispatch("field_fluid_velocity", output: advected, inputs: [velocity, force, dye], buffers: [delta, damping, forces]),
                ProceduralDispatch("field_fluid_divergence", output: divergence, inputs: [advected])
            ] + solved + [
                ProceduralDispatch("field_fluid_project", output: velocity, inputs: [advected, pressureUsed]),
                ProceduralDispatch("field_fluid_dust_predict", output: predictor, inputs: [dye, velocity], buffers: [delta]),
                ProceduralDispatch("field_fluid_dust", output: nextDye, inputs: [dye, velocity, injection, predictor], buffers: [delta, dissipation]),
                ProceduralDispatch("field_copy", output: dye, inputs: [nextDye])
            ] + holdPressure + [ProceduralDispatch("field_copy", output: destination, inputs: [nextDye])]
        try ProceduralDispatch.encode(passes, into: &graph, marking: field.initialized)
    }

    // --- [LIQUIFY]

    public static func liquify(
        _ strokes: [LiquifyStroke], source: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        try destination.validateField(inputs: [source], device: graph.commandQueue.device)
        try requireProcedural(strokes.allSatisfy(\.isValid), subject: "Liquify")
        let field = try stored(LiquifyStroke.self, at: destination, formats: [.rg32Float, .rg32Float], session: session, queue: graph.commandQueue)
        let maps = field.textures
        let steps = try strokes.enumerated().map { index, stroke throws(DomainError<MetalPipelineReason>) in
            let center = try graph.scratch.allocate(stroke.center).gpuAddress
            let translation = try graph.scratch.allocate(stroke.translation).gpuAddress
            let radius = try graph.scratch.allocate(stroke.radius).gpuAddress
            let strength = try graph.scratch.allocate(stroke.radialStrength).gpuAddress
            let rotation = try graph.scratch.allocate(stroke.rotation).gpuAddress
            return ProceduralDispatch("field_liquify", output: maps[(index + 1) % 2], inputs: [maps[index % 2]], buffers: [center, translation, radius, strength, rotation].map(BufferBinding.address))
        }
        let displacement = maps[strokes.count % 2]
        let preserve = strokes.count.isMultiple(of: 2) ? [] : [ProceduralDispatch("field_copy", output: maps[0], inputs: [displacement])]
        let passes =
            [ProceduralDispatch("field_zero", output: maps[0], buffers: [.buffer(field.initialized)], reads: [field.initialized])] + steps + [
                ProceduralDispatch("field_liquify_render", output: destination, inputs: [source, displacement])
            ] + preserve
        try ProceduralDispatch.encode(passes, into: &graph, marking: field.initialized)
    }

    // --- [WAVE]

    public static func wave(
        _ wave: Wave, deltaTime: Float, initialElevation: any MTLTexture, forcing: any MTLTexture, gradient: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        try gradient.validateField(inputs: [initialElevation, forcing], device: graph.commandQueue.device, formats: [.rg16Float, .rg32Float, .rgba16Float, .rgba32Float])
        try requireProcedural(
            wave.speed.isFinite && wave.speed >= 0 && wave.damping.isFinite && wave.gradientStrength.isFinite && wave.maximumSubsteps > 0 && deltaTime.isFinite && deltaTime >= 0, subject: "Wave")
        let field = try stored(Wave.self, at: gradient, formats: [.rg32Float, .rg32Float], session: session, queue: graph.commandQueue)
        let levels = field.textures
        let substeps = Int(min(max(1, (deltaTime * wave.speed / 0.7).rounded(.up)), Float(min(wave.maximumSubsteps, 1 << 20))))
        let speed = try graph.scratch.allocate(wave.speed).gpuAddress
        let delta = try graph.scratch.allocate(deltaTime / Float(substeps)).gpuAddress
        let damping = try graph.scratch.allocate(wave.damping).gpuAddress
        let strength = try graph.scratch.allocate(wave.gradientStrength).gpuAddress
        let inputs = [speed, delta, damping].map(BufferBinding.address)
        let seed = ProceduralDispatch("field_wave_seed", output: levels[0], inputs: [initialElevation], buffers: [.buffer(field.initialized)], reads: [field.initialized])
        let integrate = (0..<substeps).map { n in ProceduralDispatch("field_wave_equation", output: levels[(n + 1) % 2], inputs: [levels[n % 2], forcing], buffers: inputs) }
        let latest = levels[substeps % 2]
        let preserve = substeps.isMultiple(of: 2) ? [] : [ProceduralDispatch("field_copy", output: levels[0], inputs: [latest])]
        let resolve = ProceduralDispatch("field_wave_gradient", output: gradient, inputs: [latest], buffers: [.address(strength)])
        try ProceduralDispatch.encode([seed] + integrate + [resolve] + preserve, into: &graph, marking: field.initialized)
    }

    // --- [STATE]

    private static func stored(
        _ identity: Any.Type, at texture: any MTLTexture, formats: [MTLPixelFormat], session: ComputeEffectSession, queue: any MTL4CommandQueue
    ) throws(DomainError<MetalPipelineReason>) -> PersistentField {
        let width = texture.width
        let height = texture.height
        return try session.resources(of: identity, for: (width, height), by: ==, on: queue) { () throws(DomainError<MetalPipelineReason>) in
            let label = String(describing: identity)
            let marker = try session.initializationMarker(label: label)
            let textures = try formats.map { format throws(DomainError<MetalPipelineReason>) in try session.makeTexture(width: width, height: height, pixelFormat: format, label: label) }
            return PersistentField(initialized: marker, textures: textures)
        }
    }
}
