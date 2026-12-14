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
        let stride = MemoryLayout<SIMD4<Float>>.stride
        try RenderingError.require(
            size.x > 0 && size.y > 0 && count > 0 && count <= min(device.maxBufferLength / stride, Int(UInt32.max)) && lifetime.lowerBound.isFinite && lifetime.upperBound.isFinite
                && lifetime.lowerBound > 0, .parameters)
        let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: Int(size.x), height: Int(size.y), mipmapped: false)
        description.storageMode = .private
        description.usage = [.shaderRead, .shaderWrite, .renderTarget]
        let first = try VisualizationStorage.texture(description, on: device, label: "FlowTrails")
        let second = try VisualizationStorage.texture(description, on: device, label: "FlowTrails")
        let particles = try VisualizationStorage.buffer(on: device, length: count * stride, label: "FlowParticles")
        let updating = try VisualizationStorage.buffer(on: device, length: count * stride, label: "FlowParticles")
        let spawn = Pass(
            "flow_trails_seed", ["particles": .buffer(particles), "seed": .value(seed), "lifetime": .value(SIMD2(lifetime.lowerBound, lifetime.upperBound))], library: .bundle(EffectLibrary.bundle),
            grid: .threads(VisualizationStorage.grid(count)))
        let clear = Pass.render(descriptor: Self.attachment(first, load: .clear), label: "FlowTrails.Clear", [])
        return (Self(texture: first, writing: second, particles: particles, updating: updating, count: count, seed: seed, lifetime: lifetime, frame: 0), [spawn, clear])
    }

    public func advance(
        with velocity: any MTLTexture, deltaTime: Float, speed: Float, persistence: Float, radius: Float, colorReferenceStep: Float, ramp: VisualizationRamp
    ) throws(RenderingError) -> (next: Self, passes: [Pass]) {
        try VisualizationStorage.check(writing, reading: [velocity, texture])
        try RenderingError.require(!StorageIdentity.overlaps(velocity, texture), .disjointStorage)
        try RenderingError.require(
            deltaTime.isFinite && deltaTime >= 0 && speed.isFinite && speed >= 0 && (deltaTime * speed).isFinite && persistence.isFinite && persistence >= 0 && radius.isFinite && radius > 0
                && colorReferenceStep.isFinite && colorReferenceStep > 0, .parameters)
        let tick = frame &+ 1
        let step = Pass(
            "flow_trails_step",
            [
                "previous": .buffer(particles), "next": .buffer(updating), "step": .value(SIMD4(deltaTime * speed, deltaTime, lifetime.lowerBound, lifetime.upperBound)),
                "random": .value(SIMD2(seed, tick)), "vectors": .texture(velocity)
            ], library: .bundle(EffectLibrary.bundle), grid: .threads(VisualizationStorage.grid(count)))
        let retention = deltaTime == 0 ? 1 : persistence > 0 ? exp2(-deltaTime / persistence) : 0
        let extent = VisualizationStorage.extent(writing)
        let viewport = Pass.Argument.value(SIMD4(extent.x, extent.y, radius, colorReferenceStep))
        let fade = Pass.RenderCommand.draw(
            .functions(vertex: "flow_trails_screen", fragment: "flow_trails_fade", library: .bundle(EffectLibrary.bundle)), .primitives(.triangleStrip, vertexCount: 4),
            fragmentArguments: ["history": .texture(texture), "retention": .value(retention)])
        let trails = Pass.RenderCommand.draw(
            .functions(vertex: "flow_trails_vertex", fragment: "flow_trails_fragment", library: .bundle(EffectLibrary.bundle), blendModes: [.premultipliedAlpha]),
            .primitives(.triangleStrip, vertexCount: 4, instances: count),
            vertexArguments: [
                "previous": .buffer(particles), "current": .buffer(updating), "viewport": viewport,
                "colors": .buffer(try VisualizationStorage.shared(ramp.stops, on: writing.device, label: "FlowTrailRamp")), "count": .value(ramp.count)
            ], fragmentArguments: ["viewport": viewport])
        let paint = Pass.render(descriptor: Self.attachment(writing, load: .dontCare), label: "FlowTrails", [fade, trails])
        let next = Self(texture: writing, writing: texture, particles: updating, updating: particles, count: count, seed: seed, lifetime: lifetime, frame: tick)
        return deltaTime == 0 ? (self, []) : (next, [step, paint])
    }
    private static func attachment(_ target: any MTLTexture, load: MTLLoadAction) -> sending MTL4RenderPassDescriptor {
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0].texture = target
        descriptor.colorAttachments[0].loadAction = load
        descriptor.colorAttachments[0].storeAction = .store
        return descriptor
    }
}
