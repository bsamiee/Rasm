internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum FieldSimulation: Sendable {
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
        public var injectionRate: Float
        public var advectionCorrection: Float

        public init(
            damping: Float = 0.3, dissipation: Float = 0.4, buoyancy: Float = 0, swirl: Float = 0, pressureIterations: Int = 16, lightDirection: SIMD2<Float> = SIMD2(-0.5, -1),
            lightReach: Float = 0.025, shadowDepth: Float = 0.5, sourceHeight: Float = 1, injectionRate: Float = 1, advectionCorrection: Float = 1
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
            self.injectionRate = injectionRate
            self.advectionCorrection = advectionCorrection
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

    public static func fluid(
        _ fluid: Fluid, deltaTime: Float, force: any MTLTexture, injection: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph,
        obstacles: Coverage? = nil, obstacleImage: (any MTLTexture)? = nil, context: EffectContext = .idle
    ) throws(RenderingError) {
        try destination.validateField(inputs: [force, injection], device: graph.commandQueue.device)
        let settings = [deltaTime, fluid.damping, fluid.dissipation, fluid.lightReach, fluid.shadowDepth, fluid.sourceHeight, fluid.injectionRate]
        try RenderingError.require(
            settings.allSatisfy { $0.isFinite && $0 >= 0 } && [fluid.buoyancy, fluid.swirl, fluid.lightDirection.x, fluid.lightDirection.y].allSatisfy(\.isFinite)
                && (1...(Int.max / 2)).contains(fluid.pressureIterations) && fluid.sourceHeight <= 1 && (0...1).contains(fluid.advectionCorrection), .parameters)
        let mask = try blocked(by: obstacles, image: obstacleImage, over: injection, in: context, session: session.instance(ObjectIdentifier(Fluid.self)), into: &graph)
        let field = try stored(Fluid.self, at: destination, formats: [.rg32Float, .rg32Float, .r32Float, .r32Float, .rgba16Float, .rgba16Float], session: session, in: graph)
        let velocity = field.textures[0]
        let advected = field.textures[1]
        let divergence = field.textures[2]
        let pressure = field.textures[3]
        let dye = field.textures[4]
        let nextDye = field.textures[5]
        let predictor =
            deltaTime > 0 && fluid.advectionCorrection > 0
            ? try session.instance(ObjectIdentifier(Fluid.self)).resources(of: Fluid.self, for: (destination.width, destination.height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: destination.width, height: destination.height, pixelFormat: .rgba16Float, label: "Fluid.Advection")
            } : nil
        let motion = SIMD4(deltaTime, exp(-fluid.damping * deltaTime), fluid.buoyancy, fluid.swirl)
        let transport = SIMD4(deltaTime, exp(-fluid.dissipation * deltaTime), fluid.injectionRate, fluid.advectionCorrection)
        let extent = SIMD2(Float(destination.width), Float(destination.height))
        let direction = SIMD2<Double>(fluid.lightDirection)
        let travel = direction == .zero ? .zero : simd_normalize(direction) * (Double(fluid.lightReach) * Double(min(extent.x, extent.y)))
        let bounds = SIMD2<Double>(extent)
        let light = SIMD2<Float>(simd_clamp(travel, -bounds, bounds))
        let lighting = SIMD4(light.x, light.y, fluid.shadowDepth, fluid.sourceHeight * extent.y)
        let initialization = [velocity, pressure, dye].map { texture in EffectLibrary.seed("field_zero", arguments: field.seeds, textures: [texture]) }
        func step() -> [Pass] {
            let swirls = fluid.swirl != 0
            let vorticity = swirls ? [EffectLibrary.pass("field_fluid_vorticity", textures: [divergence, velocity])] : []
            let cells = destination.width * destination.height
            let pressurePasses = relaxations(sweeps: fluid.pressureIterations, over: max(destination.width, destination.height)).compactMap { half, relaxation -> Pass? in
                let parity = half % 2
                let threads = (cells + 1 - parity) / 2
                return threads > 0
                    ? EffectLibrary.pass(
                        "field_fluid_pressure", textures: [pressure, divergence, mask], buffers: [.value(SIMD2(Float(parity), relaxation))],
                        grid: .threads(MTLSize(width: threads, height: 1, depth: 1))) : nil
            }
            return vorticity + [
                EffectLibrary.pass("field_fluid_velocity", textures: [advected, velocity, force, dye, swirls ? divergence : nil, mask], buffers: [.value(motion)], constants: [0: .bool(swirls)]),
                EffectLibrary.pass("field_fluid_divergence", textures: [divergence, advected, mask])
            ] + pressurePasses + [EffectLibrary.pass("field_fluid_project", textures: [velocity, advected, pressure, mask])]
        }
        let prediction = predictor.map { EffectLibrary.pass("field_fluid_dust_predict", textures: [$0, dye, velocity, mask], buffers: [.value(deltaTime)]) }
        let passes =
            initialization + (deltaTime > 0 ? step() : []) + [prediction].compactMap(\.self) + [
                EffectLibrary.pass("field_fluid_dust", textures: [destination, nextDye, dye, velocity, injection, predictor, mask], buffers: [.value(transport), .value(lighting)])
            ]
        try EffectLibrary.encode(passes, into: &graph, retiring: field.seeds, preserving: [(nextDye, dye)])
    }

    private static func relaxations(sweeps: Int, over extent: Int) -> some Sequence<(Int, Float)> {
        let halves = 2 * sweeps
        let radius = min(Float(1).nextDown, Float(min(cos(.pi / Double(extent + 1)), 1 / cosh(3 / Double(halves)))))
        let squared = radius * radius
        return sequence(first: (0, Float(1))) { half, factor in (half + 1, 1 / (1 - squared * factor / (half == 0 ? 2 : 4))) }.lazy.prefix(halves)
    }

    public static func liquify(_ strokes: [LiquifyStroke], source: any MTLTexture, destination: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) {
        try destination.validateField(inputs: [source], device: graph.commandQueue.device)
        try RenderingError.require(strokes.allSatisfy(\.isValid), .parameters)
        let (width, height) = (destination.width, destination.height)
        let (seeds, frames) = try session.resources(of: LiquifyStroke.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
            (
                try allocator.seedArguments(MTLSize(width: width, height: height, depth: 1), label: "Liquify"),
                try AlternatingFrames { () throws(RenderingError) in try allocator.texture(width: width, height: height, pixelFormat: .rg32Float, label: "Liquify") }
            )
        }
        let (held, displaced) = frames.advance()
        let passes = [
            EffectLibrary.seed("field_zero", arguments: seeds, textures: [held]),
            EffectLibrary.pass(
                "field_liquify_render", textures: [destination, displaced, held, source], buffers: [.array(strokes.isEmpty ? [LiquifyRecord()] : strokes.map(\.record)), .value(UInt32(strokes.count))])
        ]
        try EffectLibrary.encode(passes, into: &graph, retiring: seeds)
    }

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
        let frameTime = Double(deltaTime)
        let minimumStep = Double(Float.leastNormalMagnitude)
        let courantLimit = 0.7
        let side = Double(min(gradient.width, gradient.height))
        let speed = min(Double(wave.speed) * side, courantLimit / minimumStep)
        let stableStep = speed > 0 ? courantLimit / speed : .infinity
        let desired = max(1, (frameTime * speed / courantLimit).rounded(.up))
        let available = min(Double(min(wave.maximumSubsteps, 1 << 20)), (frameTime / minimumStep).rounded(.down))
        let substeps = Int(min(desired, available))
        let step = substeps > 0 ? min(frameTime / Double(substeps), stableStep) : 0
        let inputs: [Pass.Argument] = [.value(SIMD3(Float(step), Float((step * speed) * speed), Float(exp(-Double(max(0, wave.damping)) * step))))]
        let seed = EffectLibrary.seed("field_wave_seed", arguments: field.seeds, textures: [levels[0], initialElevation, mask])
        let integrate = (0..<substeps).map { n in EffectLibrary.pass("field_wave_equation", textures: [levels[(n + 1) % 2], levels[n % 2], forcing, mask], buffers: inputs) }
        let latest = levels[substeps % 2]
        let preserve = substeps.isMultiple(of: 2) ? [] : [(latest, levels[0])]
        let resolve = EffectLibrary.pass("field_wave_gradient", textures: [gradient, latest, mask], buffers: [.value(0.5 * wave.gradientStrength)])
        try EffectLibrary.encode([seed] + integrate + [resolve], into: &graph, retiring: field.seeds, preserving: preserve)
    }

    private static func blocked(
        by coverage: Coverage?, image: (any MTLTexture)?, over source: any MTLTexture, in context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> (any MTLTexture)? {
        switch coverage {
        case .constant(0)?, nil: return nil
        case let coverage?:
            let width = source.width
            let height = source.height
            let mask = try session.resources(of: Coverage.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: width, height: height, pixelFormat: .r16Float, label: "Simulation.Obstacles")
            }
            try coverage.encode(source: source, image: image, destination: mask, context: context, budget: .full, into: &graph)
            return mask
        }
    }

    private static func stored(
        _ identity: Any.Type, at texture: any MTLTexture, formats: [MTLPixelFormat], session: ComputeEffectSession, in graph: borrowing PassGraph
    ) throws(RenderingError) -> (seeds: any MTLBuffer, textures: [any MTLTexture]) {
        let width = texture.width
        let height = texture.height
        return try session.resources(of: identity, for: (width, height), in: graph) { allocator throws(RenderingError) in
            let label = String(describing: identity)
            let seeds = try allocator.seedArguments(MTLSize(width: width, height: height, depth: 1), label: label)
            let textures = try formats.map { format throws(RenderingError) in try allocator.texture(width: width, height: height, pixelFormat: format, label: label) }
            return (seeds, textures)
        }
    }
}
