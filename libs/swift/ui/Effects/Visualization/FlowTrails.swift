@unsafe @preconcurrency public import Metal
public import Rendering

// --- [MODELS] --------------------------------------------------------------------------

public struct FlowTrails: Sendable {
    public let texture: any MTLTexture
    public let count: Int
    public let seed: UInt32
    public let lifetime: ClosedRange<Float>

    private let writing: any MTLTexture
    private let particles: any MTLBuffer
    private let updating: any MTLBuffer
    private let frame: UInt32

    private init(texture: any MTLTexture, writing: any MTLTexture, particles: any MTLBuffer, updating: any MTLBuffer, count: Int, seed: UInt32, lifetime: ClosedRange<Float>, frame: UInt32) {
        self.texture = texture
        self.writing = writing
        self.particles = particles
        self.updating = updating
        self.count = count
        self.seed = seed
        self.lifetime = lifetime
        self.frame = frame
    }

    public static func start(device: any MTLDevice, size: SIMD2<UInt16>, count: Int, lifetime: ClosedRange<Float>, seed: UInt32) throws(RenderingError) -> (state: Self, passes: [Pass]) {
        try RenderingError.require(
            size.x > 0 && size.y > 0 && count > 0 && count <= Int(UInt32.max) && lifetime.lowerBound.isFinite && lifetime.upperBound.isFinite && lifetime.lowerBound > 0, .parameters)
        let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: Int(size.x), height: Int(size.y), mipmapped: false)
        description.storageMode = .private
        description.usage = [.shaderRead, .shaderWrite, .renderTarget]
        let first = try device.texture(description, label: "FlowTrails")
        let second = try device.texture(description, label: "FlowTrails")
        let particles = try device.buffer(of: SIMD4<Float>.self, count: count, label: "FlowParticles")
        let updating = try device.buffer(of: SIMD4<Float>.self, count: count, label: "FlowParticles")
        let spawn = EffectLibrary.pass(
            "flow_trails_seed", buffers: [.buffer(particles), .value(seed), .value(SIMD2(lifetime.lowerBound, lifetime.upperBound))], grid: .threads(RasterVisualization.grid(count)))
        let clear = Pass.render(descriptor: .color(first, load: .clear), label: "FlowTrails.Clear", [])
        return (Self(texture: first, writing: second, particles: particles, updating: updating, count: count, seed: seed, lifetime: lifetime, frame: 0), [spawn, clear])
    }

    public func advance(
        with velocity: any MTLTexture, deltaTime: Float, speed: Float, persistence: Float, radius: Float, colorReferenceStep: Float, ramp: VisualizationRamp
    ) throws(RenderingError) -> (next: Self, passes: [Pass]) {
        try writing.validateWrite(inputs: [velocity, texture], matchingSize: false, usage: .renderTarget)
        try RenderingError.require(!StorageIdentity.overlaps(velocity, texture), .disjointStorage)
        try RenderingError.require(
            deltaTime.isFinite && deltaTime >= 0 && speed.isFinite && speed >= 0 && (deltaTime * speed).isFinite && persistence.isFinite && persistence >= 0 && radius.isFinite && radius > 0
                && colorReferenceStep.isFinite && colorReferenceStep > 0, .parameters)
        switch deltaTime {
        case 0: return (self, [])
        default:
            let tick = frame &+ 1
            let step = EffectLibrary.pass(
                "flow_trails_step", textures: [velocity],
                buffers: [.buffer(particles), .buffer(updating), .value(SIMD4(deltaTime * speed, deltaTime, lifetime.lowerBound, lifetime.upperBound)), .value(SIMD2(seed, tick))],
                grid: .threads(RasterVisualization.grid(count)))
            let retention = persistence > 0 ? exp2(-deltaTime / persistence) : 0
            let extent = RasterVisualization.extent(writing)
            let viewport = Pass.Argument.value(SIMD4(extent.x, extent.y, radius, colorReferenceStep))
            let fade = Pass.RenderCommand.draw(
                .functions(vertex: "flow_trails_screen", fragment: "flow_trails_fade", library: .bundle(EffectLibrary.bundle)), .primitives(.triangleStrip, vertexCount: 4),
                fragmentBindings: Pass.bindings([texture], buffers: [.value(retention)]))
            let trails = Pass.RenderCommand.draw(
                .functions(vertex: "flow_trails_vertex", fragment: "flow_trails_fragment", library: .bundle(EffectLibrary.bundle), blendModes: [.premultipliedAlpha]),
                .primitives(.triangleStrip, vertexCount: 4, instances: count),
                vertexBindings: Pass.bindings(buffers: [
                    .buffer(particles), .buffer(updating), viewport, .buffer(try writing.device.buffer(copying: ramp.stops.span, label: "FlowTrailRamp")), .value(ramp.count)
                ]), fragmentBindings: [.buffer(0): viewport])
            let paint = Pass.render(descriptor: .color(writing, load: .dontCare), label: "FlowTrails", [fade, trails])
            let next = Self(texture: writing, writing: texture, particles: updating, updating: particles, count: count, seed: seed, lifetime: lifetime, frame: tick)
            return (next, [step, paint])
        }
    }
}
