internal import EffectsLayout
public import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct FlowTrails: Sendable {
    public let texture: any MTLTexture
    public let count: Int
    public let starts: Scatter?

    private static let stream = "flow-trails"

    private let writing: any MTLTexture
    private let particles: (reading: any MTLBuffer, writing: any MTLBuffer)
    private let emission: shader_flow_emission
    private let emissionRadius: Float?
    private let picture: (any MTLTexture)?
    private let frame: UInt32
    private let elapsed: Double

    public var seed: UInt32 { emission.seed }
    public var lifetime: ClosedRange<Float> { emission.lifetime.x...emission.lifetime.y }

    public static func start(
        device: any MTLDevice, size: SIMD2<UInt16>, count: Int, lifetime: ClosedRange<Float>, seed: UInt32, starts: Scatter? = nil, uniformRadius: Float = 1.5,
        picture: (texture: any MTLTexture, space: PixelColorSpace)? = nil
    ) throws(RenderingError) -> (state: Self, passes: [Pass]) {
        try RenderingError.require(size.x > 0 && size.y > 0 && count > 0 && count <= Int(UInt32.max) && lifetime.lowerBound > 0 && lifetime.upperBound.isFinite, .parameters)
        let emissionRadius = starts == nil ? uniformRadius : nil
        let extent = SIMD2<Float>(size)
        let smallestCell = 0.5 / Double(min(size.x, size.y))
        try RenderingError.require(starts.map { $0.spacing.isFinite && $0.spacing >= smallestCell } ?? true, .parameters)
        let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: Int(size.x), height: Int(size.y), mipmapped: false)
        description.storageMode = .private
        description.usage = [.shaderRead, .shaderWrite, .renderTarget]
        let first = try device.texture(description, label: "FlowTrails")
        let second = try device.texture(description, label: "FlowTrails")
        let particles = try device.buffer(of: shader_flow_particle.self, count: count, label: "FlowParticles")
        let updating = try device.buffer(of: shader_flow_particle.self, count: count, label: "FlowParticles")
        let emission = shader_flow_emission(extent: extent, lifetime: SIMD2(lifetime.lowerBound, lifetime.upperBound), seed: seed, encoding: .init())
        let light = try picture.map { picture throws(RenderingError) in
            let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: picture.texture.width, height: picture.texture.height, mipmapped: false)
            (description.storageMode, description.usage) = (.private, [.shaderRead, .shaderWrite])
            return try device.texture(description, label: "FlowTrails.Light")
        }
        let lightening = try zip([picture].compactMap(\.self), [light].compactMap(\.self)).flatMap { picture, light throws(RenderingError) in
            let stored = metal_pixel_encoding(space: picture.space.stored(in: picture.texture.pixelFormat))
            return try ImagePresentation.copy(picture.texture, into: light, color: .init(from: stored, to: metal_pixel_encoding(space: .extendedLinearSRGB, alpha: .straight)))
        }
        let spawn = EffectLibrary.pass(
            "flow_trails_seed", buffers: [.buffer(particles), .value(emission)] + (try starts.arguments(at: 0, over: extent, reading: light, stream: Self.stream, on: device)),
            grid: .threads(RasterVisualization.grid(count)))
        let clear = Pass.render(into: first, label: "FlowTrails.Clear")
        return (
            Self(
                texture: first, count: count, starts: starts, writing: second, particles: (particles, updating), emission: emission, emissionRadius: emissionRadius, picture: light,
                frame: 0, elapsed: 0), lightening + [spawn, clear]
        )
    }

    public func advance(
        with velocity: any MTLTexture, deltaTime: Float, speed: Float, fadeHalfLife: Float, colorReferenceSpeed: Float, ramp: VisualizationRamp, radius: Float? = nil, depositsPerSecond: Float = 60,
        ageFalloff: Float = 1, feather: Float = 1
    ) throws(RenderingError) -> (next: Self, passes: [Pass]) {
        let radius = radius ?? emissionRadius
        let travel = deltaTime * speed
        let deposits = deltaTime * depositsPerSecond
        let reference = deltaTime * colorReferenceSpeed
        try RenderingError.require(
            deltaTime.isFinite && deltaTime >= 0 && travel.isFinite && speed >= 0 && fadeHalfLife.isFinite && fadeHalfLife >= 0 && (radius.map { $0.isFinite && $0 > 0 } ?? true)
                && colorReferenceSpeed.isFinite && colorReferenceSpeed > 0 && reference.isFinite && deposits.isFinite && depositsPerSecond >= 0, .parameters)
        switch deltaTime {
        case 0: return (self, [])
        default:
            let elapsed = elapsed + Double(deltaTime)
            let tick = frame &+ 1
            let step = EffectLibrary.pass(
                "flow_trails_step", textures: [velocity],
                buffers: [.buffer(particles.reading), .buffer(particles.writing), .value(shader_flow_step(travel: travel, elapsed: deltaTime)), .value(emission)]
                    + (try starts.arguments(at: elapsed, over: emission.extent, reading: picture, stream: Self.stream, on: velocity.device)), grid: .threads(RasterVisualization.grid(count)))
            let retention = fadeHalfLife > 0 ? exp2(-deltaTime / fadeHalfLife) : 0
            let fade = Pass.RenderCommand.draw(
                .functions(vertex: "viewport_fullscreen_vertex", fragment: "flow_trails_fade", library: .bundle(EffectLibrary.bundle)), .primitives(.triangle, vertexCount: 3),
                fragmentBindings: Pass.bindings([texture], buffers: [.value(retention), .value(tick)]))
            let paint = Pass.render(into: writing, load: .dontCare, label: "FlowTrails") {
                fade
                switch deposits {
                case 0: []
                default:
                    let style = Pass.Argument.value(
                        shader_trail_style(
                            viewport: emission.extent, radius: radius ?? 0, reference: reference, age_falloff: RasterVisualization.nonnegative(ageFalloff, fallback: 1),
                            feather: RasterVisualization.nonnegative(feather, fallback: 1), colors: ramp.count, reserved: 0))
                    Pass.RenderCommand.draw(
                        .functions(vertex: "flow_trails_vertex", fragment: "flow_trails_fragment", library: .bundle(EffectLibrary.bundle), blendModes: [.premultipliedAlpha]),
                        .primitives(.triangleStrip, vertexCount: 4, instances: count),
                        vertexBindings: Pass.bindings(buffers: [.buffer(particles.reading), .buffer(particles.writing), style, .array(ramp.stops, accesses: [])]),
                        fragmentBindings: Pass.bindings(buffers: [style, .value(deposits)]))
                }
            }
            let next = Self(
                texture: writing, count: count, starts: starts, writing: texture, particles: (particles.writing, particles.reading), emission: emission, emissionRadius: emissionRadius,
                picture: picture, frame: tick, elapsed: elapsed)
            return (next, [step, paint])
        }
    }
}
