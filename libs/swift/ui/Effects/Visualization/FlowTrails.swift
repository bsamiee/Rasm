internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct FlowTrails: Sendable {
    public let texture: any MTLTexture
    public let count: Int
    public let starts: Scatter?

    private let writing: any MTLTexture
    private let particles: (reading: any MTLBuffer, writing: any MTLBuffer)
    private let emission: FlowEmissionRecord
    private let picture: (any MTLTexture)?
    private let frame: UInt32
    private let elapsed: Double

    public var seed: UInt32 { emission.seed }
    public var lifetime: ClosedRange<Float> { emission.lifetime.x...emission.lifetime.y }

    public static func start(
        device: any MTLDevice, size: SIMD2<UInt16>, count: Int, lifetime: ClosedRange<Float>, seed: UInt32, starts: Scatter? = nil,
        picture: (texture: any MTLTexture, space: PixelColorSpace)? = nil
    ) throws(RenderingError) -> (state: Self, passes: [Pass]) {
        try RenderingError.require(
            size.x > 0 && size.y > 0 && count > 0 && count <= Int(UInt32.max) && lifetime.lowerBound > 0 && lifetime.upperBound.isFinite, .parameters)
        let scatter = starts?.record(at: 0) ?? ScatterRecord()
        let needsPicture = [scatter.density, scatter.size, scatter.gain].contains { coverage in
            switch coverage.kind {
            case .light, .stretched, .contained, .covering: true
            case .constant, .linear, .rounded, .clouds, .clusters: false
            }
        }
        try RenderingError.require(!needsPicture || picture != nil, .effectCase)
        let extent = SIMD2<Float>(size)
        let smallestCell = 0.5 / Double(min(size.x, size.y))
        try RenderingError.require(starts.map { $0.spacing.isFinite && $0.spacing >= smallestCell } ?? true, .parameters)
        let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: Int(size.x), height: Int(size.y), mipmapped: false)
        description.storageMode = .private
        description.usage = [.shaderRead, .shaderWrite, .renderTarget]
        let first = try device.texture(description, label: "FlowTrails")
        let second = try device.texture(description, label: "FlowTrails")
        try first.validateWrite(inputs: [picture?.texture].compactMap(\.self), matchingSize: false, usage: .renderTarget)
        let particles = try device.buffer(of: FlowParticleRecord.self, count: count, label: "FlowParticles")
        let updating = try device.buffer(of: FlowParticleRecord.self, count: count, label: "FlowParticles")
        let emission = FlowEmissionRecord(
            extent: extent, lifetime: SIMD2(lifetime.lowerBound, lifetime.upperBound), seed: seed,
            encoding: picture.map { $0.space.stored(in: $0.texture.pixelFormat).displayEncoding } ?? .linearSRGB)
        let spawn = EffectLibrary.pass(
            "flow_trails_seed", textures: [picture?.texture], buffers: [.buffer(particles), .value(emission), .value(scatter)], grid: .threads(RasterVisualization.grid(count)))
        let clear = Pass.render(descriptor: .color(first, load: .clear), label: "FlowTrails.Clear", [])
        return (Self(texture: first, count: count, starts: starts, writing: second, particles: (particles, updating), emission: emission, picture: picture?.texture, frame: 0, elapsed: 0), [spawn, clear])
    }

    public func advance(
        with velocity: any MTLTexture, deltaTime: Float, speed: Float, fadeHalfLife: Float, radius: Float? = nil, colorReferenceSpeed: Float, ramp: VisualizationRamp,
        depositsPerSecond: Float = 60
    ) throws(RenderingError) -> (next: Self, passes: [Pass]) {
        try writing.validateWrite(inputs: [velocity, texture], matchingSize: false, usage: .renderTarget)
        try RenderingError.require(!StorageIdentity.overlaps(velocity, texture), .disjointStorage)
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
                "flow_trails_step", textures: [velocity, picture],
                buffers: [.buffer(particles.reading), .buffer(particles.writing), .value(SIMD2(travel, deltaTime)), .value(emission), .value(starts?.record(at: elapsed) ?? ScatterRecord())],
                grid: .threads(RasterVisualization.grid(count)))
            let retention = fadeHalfLife > 0 ? exp2(-deltaTime / fadeHalfLife) : 0
            let viewport = Pass.Argument.value(SIMD4(emission.extent.x, emission.extent.y, radius ?? (starts == nil ? 1.5 : 0), reference))
            let fade = Pass.RenderCommand.draw(
                .functions(vertex: "flow_trails_screen", fragment: "flow_trails_fade", library: .bundle(EffectLibrary.bundle)), .primitives(.triangleStrip, vertexCount: 4),
                fragmentBindings: Pass.bindings([texture], buffers: [.value(retention), .value(tick)]))
            let trails = Pass.RenderCommand.draw(
                .functions(vertex: "flow_trails_vertex", fragment: "flow_trails_fragment", library: .bundle(EffectLibrary.bundle), blendModes: [.premultipliedAlpha]),
                .primitives(.triangleStrip, vertexCount: 4, instances: count),
                vertexBindings: Pass.bindings(buffers: [
                    .buffer(particles.reading), .buffer(particles.writing), viewport, .buffer(try writing.device.buffer(copying: ramp.stops.span, label: "FlowTrailRamp")), .value(ramp.count)
                ]), fragmentBindings: [.buffer(0): .value(deposits)])
            let paint = Pass.render(descriptor: .color(writing, load: .dontCare), label: "FlowTrails", deposits > 0 ? [fade, trails] : [fade])
            let next = Self(
                texture: writing, count: count, starts: starts, writing: texture, particles: (particles.writing, particles.reading), emission: emission, picture: picture, frame: tick, elapsed: elapsed)
            return (next, [step, paint])
        }
    }
}
