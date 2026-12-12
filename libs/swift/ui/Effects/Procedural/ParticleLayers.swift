internal import Interface
public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct CelebrationBurst: SurfaceEffect, FiniteSurfaceEffect {
    public let startTime: Double
    public let origin: SIMD2<Float>
    public let duration: Float
    public let colors: [SIMD4<Float>]
    public let count: Int
    public let sizePixels: Float
    public let speedPixels: Float
    public let gravity: Float
    public let drag: Float
    public let spread: Float
    public let seed: UInt32

    public init(
        startTime: Double, origin: SIMD2<Float> = SIMD2(0.5, 0.7), duration: Float = 1.2, colors: [SIMD4<Float>] = [], count: Int = 96, sizePixels: Float = 5, speedPixels: Float = 350,
        gravity: Float = 450, drag: Float = 1.4, spread: Float = .pi, seed: UInt32 = 42
    ) {
        self.startTime = startTime
        self.origin = origin
        self.duration = duration
        self.colors = colors
        self.count = count
        self.sizePixels = sizePixels
        self.speedPixels = speedPixels
        self.gravity = gravity
        self.drag = drag
        self.spread = spread
        self.seed = seed
    }

    public var drivers: EffectDriver { .clock }

    private func lifetime(in budget: EffectBudget) -> Range<Double>? {
        let lifetime = budget == .reduced || budget == .minimal ? min(0.25, duration) : duration
        let end = startTime + Double(lifetime)
        return startTime.isFinite && end.isFinite && end > startTime ? startTime..<end : nil
    }

    internal func animationWindows(in _: CGSize, budget: EffectBudget) -> [Range<Double>]? { lifetime(in: budget).map { [$0] } ?? [] }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        lifetime(in: budget)?.contains(context.time) == true
            ? [
                .surface(.overlay, configuration: .init(drawableAccess: .renderAttachment), cadence: .demand) { graph, drawable, _, _, _, budget, _ throws(DomainError<MetalPipelineReason>) in
                    try encode(at: context.time, destination: drawable.texture, context: context, budget: budget, into: &graph)
                }
            ] : []
    }

    public func encode(at time: Double, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        try requireProcedural(
            [origin.x, origin.y, duration, sizePixels, speedPixels, gravity, drag, spread].allSatisfy(\.isFinite) && startTime.isFinite && time.isFinite && duration > 0 && sizePixels > 0
                && speedPixels >= 0 && drag >= 0 && 1...Int(UInt32.max) ~= count, subject: "Celebration burst")
        let reduced = budget == .reduced || budget == .minimal
        let lifetime = reduced ? min(0.25, duration) : duration
        let age = Float(max(0, time - startTime))
        let tint = colors.isEmpty ? [context.theme.accent] : colors
        try requireProcedural(UInt32(exactly: tint.count) != nil, subject: "Celebration palette")
        let layout = try graph.scratch.allocate(SIMD4(origin.x, origin.y, Float(destination.width), Float(destination.height))).gpuAddress
        let launch = try graph.scratch.allocate(SIMD4(drag, sizePixels, speedPixels, spread)).gpuAddress
        let physics = try graph.scratch.allocate(SIMD4(min(age, lifetime), lifetime, gravity, reduced ? 1 : 0)).gpuAddress
        let palette = try graph.scratch.allocate(tint.span).gpuAddress
        let size = try graph.scratch.allocate(UInt32(tint.count)).gpuAddress
        let key = try graph.scratch.allocate(seed).gpuAddress
        let visible = time >= startTime && age < lifetime
        try ParticleLayers.draw(
            ("celebration_burst", "celebration_paper"), destination: destination, vertices: 4, instances: visible ? (reduced ? 1 : count) : 0,
            buffers: [layout, launch, physics, palette, size, key].map(BufferBinding.address), into: &graph)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public enum ParticleLayers: Sendable {
    // --- [IMAGE]

    public static func imageMorph(
        from source: any MTLTexture, to target: any MTLTexture, destination: any MTLTexture, spacing: Int, pointRadius: Float, progress: Float, turbulence: Float, into graph: inout PassGraph,
        seed: UInt32 = 0
    ) throws(DomainError<MetalPipelineReason>) {
        try destination.validateField(inputs: [source, target], device: graph.commandQueue.device, matchingSize: false)
        try requireProcedural(spacing > 0 && pointRadius.isFinite && pointRadius > 0 && progress.isFinite && turbulence.isFinite, subject: "Image particles")
        let columns = (destination.width - 1) / spacing + 1
        let rows = (destination.height - 1) / spacing + 1
        try requireProcedural(UInt32(exactly: columns * rows) != nil, subject: "Image lattice")
        let particleCount = columns * rows
        let device = graph.commandQueue.device
        let allocator = ComputeEffectSession(device: device)
        let byteLength = particleCount * MemoryLayout<SIMD4<Float>>.stride
        let geometry = try allocator.makeBuffer(length: byteLength, options: .storageModePrivate, label: "ImageParticles.Geometry")
        let ink = try allocator.makeBuffer(length: byteLength, options: .storageModePrivate, label: "ImageParticles.Ink")
        let extent = SIMD2(Float(destination.width), Float(destination.height))
        let fitted = [source, target].map { image in
            let size = SIMD2(Float(image.width), Float(image.height))
            let placed = size * min(extent.x / size.x, extent.y / size.y)
            let origin = (extent - placed) * 0.5
            return SIMD4(origin.x, origin.y, placed.x, placed.y)
        }
        let layout = try graph.scratch.allocate(extent).gpuAddress
        let lattice = try graph.scratch.allocate(SIMD2(UInt32(columns), UInt32(rows))).gpuAddress
        let first = try graph.scratch.allocate(fitted[0]).gpuAddress
        let second = try graph.scratch.allocate(fitted[1]).gpuAddress
        let motion = try graph.scratch.allocate(SIMD4(min(max(0, progress), 1), turbulence, pointRadius, 0)).gpuAddress
        let randomness = try graph.scratch.allocate(seed).gpuAddress
        let evaluate = ProceduralDispatch(
            "image_particles", textures: [source, target], buffers: [.buffer(geometry), .buffer(ink)] + [lattice, first, second, motion, randomness].map(BufferBinding.address),
            reads: [source, target], writes: [geometry, ink], grid: MTLSize(width: particleCount, height: 1, depth: 1))
        try ProceduralDispatch.encode([evaluate], into: &graph)
        try draw(
            ("image_particles_vertex", "image_particles_ink"), destination: destination, vertices: 4, instances: particleCount, buffers: [.buffer(geometry), .buffer(ink), .address(layout)],
            into: &graph, reads: [geometry, ink])
    }

    // --- [RIBBONS]

    public static func curlRibbons(
        destination: any MTLTexture, session: ComputeEffectSession, count: Int, halfWidth: Float, scale: Float, travel: Float, root: SIMD4<Float>, tip: SIMD4<Float>, into graph: inout PassGraph,
        length: Int = 32, seed: UInt32 = 0
    ) throws(DomainError<MetalPipelineReason>) {
        let width = destination.width
        let height = destination.height
        let device = graph.commandQueue.device
        let capacity = min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<SIMD2<Float>>.stride)
        try requireProcedural(
            length > 1 && length <= capacity / 2 && 1...(capacity / length) ~= count && [halfWidth, scale, travel].allSatisfy(\.isFinite) && halfWidth > 0 && scale > 0 && travel >= 0
                && destination.device === device && destination.usage.contains(.renderTarget), subject: "Curl ribbons")
        let shape = (width, height, count, length, seed)
        let cache: RibbonHistory = try session.resources(of: RibbonHistory.self, for: shape, on: graph.commandQueue) { () throws(DomainError<MetalPipelineReason>) in
            RibbonHistory(
                positions: try session.makeBuffer(length: count * length * MemoryLayout<SIMD2<Float>>.stride, options: .storageModePrivate, label: "Ribbons.Positions"),
                head: try session.initializationMarker(label: "Ribbons.Head"))
        }
        let size = try graph.scratch.allocate(UInt32(length)).gpuAddress
        let bounds = try graph.scratch.allocate(SIMD2(Float(width), Float(height))).gpuAddress
        let key = try graph.scratch.allocate(seed).gpuAddress
        let step = try graph.scratch.allocate(SIMD2(scale, travel)).gpuAddress
        let ring: [BufferBinding] = [.buffer(cache.positions), .buffer(cache.head), .address(size), .address(bounds), .address(key)]
        let initialize = ProceduralDispatch("curl_ribbons_seed", textures: [], buffers: ring, reads: [cache.head], writes: [cache.positions], grid: MTLSize(width: count * length, height: 1, depth: 1))
        let advance = ProceduralDispatch(
            "curl_ribbons_step", textures: [], buffers: ring + [.address(step)], reads: [cache.head, cache.positions], writes: [cache.positions], grid: MTLSize(width: count, height: 1, depth: 1))
        let turn = ProceduralDispatch(
            "curl_ribbons_advance", textures: [], buffers: [.buffer(cache.head), .address(size)], reads: [cache.head], writes: [cache.head], grid: MTLSize(width: 1, height: 1, depth: 1))
        let layout = try graph.scratch.allocate(SIMD4(Float(width), Float(height), halfWidth, Float(min(width, height)) * 0.5)).gpuAddress
        let near = try graph.scratch.allocate(root).gpuAddress
        let far = try graph.scratch.allocate(tip).gpuAddress
        try ProceduralDispatch.encode([initialize, advance, turn], into: &graph)
        try draw(
            ("curl_ribbons", "curl_ribbons_ink"), destination: destination, vertices: length * 2, instances: count,
            buffers: [.buffer(cache.positions), .buffer(cache.head), .address(size), .address(layout), .address(near), .address(far)], into: &graph, reads: [cache.positions, cache.head])
    }

    private struct RibbonHistory: Sendable {
        let positions: any MTLBuffer
        let head: any MTLBuffer
    }

    // --- [DRAWING]

    fileprivate static func draw(
        _ functions: (vertex: String, fragment: String), destination: any MTLTexture, vertices: Int, instances: Int, buffers: [BufferBinding], into graph: inout PassGraph,
        textures: [any MTLTexture] = [], reads: [any MTLAllocation] = []
    ) throws(DomainError<MetalPipelineReason>) {
        let device = graph.commandQueue.device
        try requireProcedural(destination.textureType == .type2D && destination.device === device && destination.usage.contains(.renderTarget), subject: functions.vertex)
        let pipeline = try EffectLibrary.additivePipeline(vertex: functions.vertex, fragment: functions.fragment, pixelFormat: destination.pixelFormat, device: device)
        let table = try graph.argumentTable(buffers: buffers, textures: textures)
        let descriptor = MTL4RenderPassDescriptor()
        let attachment = descriptor.colorAttachments[0]
        attachment?.texture = destination
        attachment?.loadAction = .clear
        attachment?.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        attachment?.storeAction = .store
        let usages = (reads + textures).map { PassResourceUsage(resource: $0, access: .read(stages: .vertex)) } + [PassResourceUsage(resource: destination, access: .write(stages: .fragment))]
        try graph.renderPass(descriptor: descriptor, label: functions.vertex, usages: usages) { scope in
            switch instances {
            case 0: break
            default:
                scope.setRenderPipelineState(pipeline)
                scope.setArgumentTable(table, atStages: .vertex)
                scope.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: vertices, instanceCount: instances)
            }
        }
    }
}
