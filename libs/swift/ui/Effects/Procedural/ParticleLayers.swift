internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct CelebrationBurst: SurfaceEffect, FiniteSurfaceEffect {
    private static let functions = (vertex: "celebration_burst", fragment: "celebration_paper")
    private static let pipeline = EffectLibrary.Pipeline.render(vertex: functions.vertex, fragment: functions.fragment, blend: .additive)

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
                .surface(.overlay, configuration: .init(drawableAccess: .renderAttachment), cadence: .demand, pipelines: [Self.pipeline]) {
                    graph, drawable, _, _, _, budget, _ throws(RenderingError) in try encode(at: context.time, destination: drawable.texture, context: context, budget: budget, into: &graph)
                }
            ] : []
    }

    public func encode(at time: Double, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(RenderingError) {
        try RenderingError.require(
            [origin.x, origin.y, duration, sizePixels, speedPixels, gravity, drag, spread].allSatisfy(\.isFinite) && startTime.isFinite && time.isFinite && duration > 0 && sizePixels > 0
                && speedPixels >= 0 && drag >= 0 && 1...Int(UInt32.max) ~= count, .parameters)
        let reduced = budget == .reduced || budget == .minimal
        let lifetime = reduced ? min(0.25, duration) : duration
        let age = Float(max(0, time - startTime))
        let tint = colors.isEmpty ? [context.theme.accent] : colors
        try RenderingError.require(UInt32(exactly: tint.count) != nil, .capacity(tint.count, limit: Int(UInt32.max)))
        let layout = try graph.scratch.allocate(SIMD4(origin.x, origin.y, Float(destination.width), Float(destination.height))).binding
        let launch = try graph.scratch.allocate(SIMD4(drag, sizePixels, speedPixels, spread)).binding
        let physics = try graph.scratch.allocate(SIMD4(min(age, lifetime), lifetime, gravity, reduced ? 1 : 0)).binding
        let palette = try graph.scratch.allocate(tint.span).binding
        let size = try graph.scratch.allocate(UInt32(tint.count)).binding
        let key = try graph.scratch.allocate(seed).binding
        let visible = time >= startTime && age < lifetime
        try ParticleLayers.draw(
            Self.functions, destination: destination, vertices: 4, instances: visible ? (reduced ? 1 : count) : 0, buffers: [layout, launch, physics, palette, size, key], into: &graph)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public enum ParticleLayers: Sendable {
    // --- [IMAGE]

    public enum ImageOrder: UInt32, Sendable {
        case position
        case luminance
    }

    public struct ImagePointPair: Sendable {
        public let sourceUV: SIMD2<Float>?
        public let targetUV: SIMD2<Float>?

        public init(sourceUV: SIMD2<Float>?, targetUV: SIMD2<Float>?) {
            self.sourceUV = sourceUV
            self.targetUV = targetUV
        }
    }

    public enum ImageCorrespondence: Sendable {
        case aligned
        case covered(order: ImageOrder, minimumAlpha: Float = 0)
        case preparedCoverage(CoveredImageCorrespondence, sourceRevision: UInt64, targetRevision: UInt64)
        case authored([ImagePointPair])
    }

    public struct CoveredImageCorrespondence: Sendable {
        public let sourcePointCount: Int
        public let targetPointCount: Int

        fileprivate let source: any MTLTexture
        fileprivate let target: any MTLTexture
        fileprivate let sourceRevision: UInt64
        fileprivate let targetRevision: UInt64
        fileprivate let extent: SIMD2<Int>
        fileprivate let spacing: Int
        fileprivate let layout: ImageLattice
        fileprivate let keys: ImageKeys
    }

    fileprivate struct ImageKeys: Sendable {
        let buffer: any MTLBuffer
        let halfSlots: Int
        let countsOffset: Int
        let drawOffset: Int
        let dispatchOffset: Int

        init(count: UInt64, device: any MTLDevice, options: MTLResourceOptions) throws(RenderingError) {
            try RenderingError.require(1...(UInt64(1) << (UInt32.bitWidth - 2)) ~= count, .parameters)
            halfSlots = 1 << (Int.bitWidth - (Int(count) - 1).leadingZeroBitCount)
            drawOffset = 2 * halfSlots * MemoryLayout<SIMD2<UInt32>>.stride
            countsOffset = drawOffset + MemoryLayout<MTLDrawPrimitivesIndirectArguments>.stride
            dispatchOffset = countsOffset + MemoryLayout<SIMD2<UInt32>>.stride
            let length = dispatchOffset + MemoryLayout<MTLDispatchThreadsIndirectArguments>.stride
            buffer = try ComputeEffectSession(device: device).makeBuffer(length: length, options: options, label: "ImageParticles.Order")
        }
    }

    fileprivate struct ImageLattice: Sendable {
        let pixels: SIMD2<Float>
        let bounds: [SIMD4<Float>]
        let grids: SIMD4<UInt32>
        let count: UInt64

        init(images: [any MTLTexture], extent: SIMD2<Int>, spacing: Int, aligned: Bool) {
            let pixels = SIMD2(Float(extent.x), Float(extent.y))
            self.pixels = pixels
            let bounds = images.map { image in
                let size = SIMD2(Float(image.width), Float(image.height))
                let placed = size * min(pixels.x / size.x, pixels.y / size.y)
                let origin = (pixels - placed) * 0.5
                return SIMD4(origin.x, origin.y, placed.x, placed.y)
            }
            self.bounds = bounds
            let grids = bounds.map { frame in
                let width = aligned ? extent.x : min(extent.x, Int(frame.z.rounded(.up)))
                let height = aligned ? extent.y : min(extent.y, Int(frame.w.rounded(.up)))
                return SIMD2(UInt32((width - 1) / spacing + 1), UInt32((height - 1) / spacing + 1))
            }
            self.grids = SIMD4(lowHalf: grids[0], highHalf: grids[1])
            count = grids.map { UInt64($0.x) * UInt64($0.y) }.max() ?? 0
        }
    }

    /// Prepares coverage for the supplied pixel revisions after their producers succeed.
    /// Rebuild the correspondence after changing either image, the fit extent, spacing, order, or alpha cutoff.
    @concurrent public static func prepareCoveredImageCorrespondence(
        from source: any MTLTexture, sourceRevision: UInt64, to target: any MTLTexture, targetRevision: UInt64, extent: SIMD2<Int>, spacing: Int, order: ImageOrder, on ring: FrameRing,
        minimumAlpha: Float = 0, after producers: [GPUSubmission] = []
    ) async throws(RenderingError) -> CoveredImageCorrespondence {
        let images = [source, target]
        try validateImageTextures(images, device: ring.device)
        try RenderingError.require(spacing > 0 && 1...Int(UInt32.max) ~= extent.x && 1...Int(UInt32.max) ~= extent.y && 0...1 ~= minimumAlpha, .parameters)
        let layout = ImageLattice(images: images, extent: extent, spacing: spacing, aligned: false)
        let keys = try ImageKeys(count: layout.count, device: ring.device, options: .storageModeShared)
        let ticket = try await ring.submit(label: "Image particle correspondence", after: producers) { graph throws(RenderingError) in
            let lattice = try graph.scratch.allocate(layout.grids).binding
            let bounds = try graph.scratch.allocate(layout.bounds.span).binding
            try sortImagePoints(images, keys: keys, order: order, minimumAlpha: minimumAlpha, lattice: lattice, bounds: bounds, extent: layout.pixels, into: &graph, groupWidth: 1)
        }
        _ = try await ticket.completion()
        let counts = unsafe keys.buffer.contents().load(fromByteOffset: keys.countsOffset, as: SIMD2<UInt32>.self)
        try RenderingError.require(Int(max(counts.x, counts.y)) <= particleLimit(on: ring.device), .capacity(Int(max(counts.x, counts.y)), limit: particleLimit(on: ring.device)))
        return CoveredImageCorrespondence(
            sourcePointCount: Int(counts.x), targetPointCount: Int(counts.y), source: source, target: target, sourceRevision: sourceRevision, targetRevision: targetRevision, extent: extent,
            spacing: spacing, layout: layout, keys: keys)
    }

    public static func imageMorph(
        from source: any MTLTexture, to target: any MTLTexture, destination: any MTLTexture, spacing: Int, pointRadius: Float, progress: Float, turbulence: Float, into graph: inout PassGraph,
        seed: UInt32 = 0, correspondence: ImageCorrespondence = .aligned
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        let images = [source, target]
        try destination.validateField(inputs: images, device: device, matchingSize: false)
        try validateImageTextures(images, device: device)
        try RenderingError.require(destination.usage.contains(.renderTarget), .textureUsage(destination.usage))
        try RenderingError.require(spacing > 0 && pointRadius.isFinite && pointRadius > 0 && progress.isFinite && turbulence.isFinite, .parameters)
        let extent = SIMD2(destination.width, destination.height)
        let layout =
            switch correspondence {
            case .aligned: ImageLattice(images: images, extent: extent, spacing: spacing, aligned: true)
            case .covered, .authored: ImageLattice(images: images, extent: extent, spacing: spacing, aligned: false)
            case .preparedCoverage(let prepared, let sourceRevision, let targetRevision)
            where source === prepared.source && target === prepared.target && prepared.sourceRevision == sourceRevision && prepared.targetRevision == targetRevision && prepared.extent == extent
                && prepared.spacing == spacing:
                prepared.layout
            case .preparedCoverage:
                throw RenderingError(.unmet(.parameters))
            }
        let bound = try graph.scratch.allocate(layout.bounds.span).binding
        let lattice = try graph.scratch.allocate(layout.grids).binding
        let limit = particleLimit(on: device)
        let pairing: (count: Int, mode: UInt32, halfSlots: UInt32, binding: BufferBinding, dynamic: (keys: ImageKeys, order: ImageOrder, minimumAlpha: Float)?)
        switch correspondence {
        case .aligned:
            try RenderingError.require(layout.count <= UInt64(limit), .capacity(Int(clamping: layout.count), limit: limit))
            pairing = (Int(layout.count), 0, 0, lattice, nil)
        case .covered(let order, let minimumAlpha):
            try RenderingError.require(layout.count <= UInt64(limit), .capacity(Int(clamping: layout.count), limit: limit))
            try RenderingError.require(0...1 ~= minimumAlpha, .parameters)
            let keys = try ImageKeys(count: layout.count, device: device, options: .storageModePrivate)
            pairing = (Int(layout.count), 1, UInt32(keys.halfSlots), .buffer(keys.buffer), (keys, order, minimumAlpha))
        case .preparedCoverage(let prepared, _, _): pairing = (max(prepared.sourcePointCount, prepared.targetPointCount), 1, UInt32(prepared.keys.halfSlots), .buffer(prepared.keys.buffer), nil)
        case .authored(let pairs):
            try RenderingError.require(pairs.count <= limit, .capacity(pairs.count, limit: limit))
            try RenderingError.require(
                pairs.allSatisfy { pair in
                    let endpoints = [pair.sourceUV, pair.targetUV].compactMap(\.self)
                    return !endpoints.isEmpty && endpoints.allSatisfy { 0...1 ~= $0.x && 0...1 ~= $0.y }
                }, .parameters)
            let outside = SIMD2<Float>(repeating: -1)
            let authored = pairs.map { pair in
                let a = pair.sourceUV ?? outside
                let b = pair.targetUV ?? outside
                return SIMD4(a.x, a.y, b.x, b.y)
            }
            pairing = (pairs.count, 2, 0, try graph.scratch.allocate(authored.span).binding, nil)
        }
        let functions = (vertex: "image_particles_vertex", fragment: "image_particles_ink")
        switch pairing.count {
        case 0: try draw(functions, destination: destination, vertices: imageParticleVertices, instances: 0, buffers: [], into: &graph)
        default:
            let particles = try ComputeEffectSession(device: device).makeBuffer(length: pairing.count * particleStride, options: .storageModePrivate, label: "ImageParticles.Points")
            let parameters = try graph.scratch.allocate(SIMD4(pairing.mode, pairing.halfSlots, seed, 0)).binding
            let motion = try graph.scratch.allocate(SIMD4(min(max(0, progress), 1), turbulence, pointRadius, 0)).binding
            let viewport = try graph.scratch.allocate(layout.pixels).binding
            let function = "image_particles"
            let pipeline = try EffectLibrary.computePipeline(function, device: device)
            let grid = MTLSize(width: pairing.count, height: 1, depth: 1)
            let group = try Renderer.threadgroupSize(for: .threads(grid), pipeline: pipeline)
            switch pairing.dynamic {
            case let dynamic?:
                try sortImagePoints(
                    images, keys: dynamic.keys, order: dynamic.order, minimumAlpha: dynamic.minimumAlpha, lattice: lattice, bounds: bound, extent: layout.pixels, into: &graph,
                    groupWidth: UInt32(group.width))
            case nil: break
            }
            let evaluate = ProceduralDispatch(
                function, textures: images, buffers: [.buffer(particles), lattice, bound, motion, parameters, pairing.binding], reads: images, writes: [particles], grid: grid)
            try PassResourceUsage.validateTextureBindings(evaluate.usages)
            let table = try graph.argumentTable(buffers: evaluate.buffers, textures: images)
            try graph.computePass(label: function, usages: evaluate.usages) { scope in
                scope.setComputePipelineState(pipeline)
                scope.setArgumentTable(table)
                switch pairing.dynamic {
                case let dynamic?: scope.encoder.dispatchThreads(indirectBuffer: dynamic.keys.buffer.gpuAddress + UInt64(dynamic.keys.dispatchOffset))
                case nil: scope.dispatchThreads(grid, threadsPerThreadgroup: group)
                }
            }
            try draw(
                functions, destination: destination, vertices: imageParticleVertices, instances: pairing.count, buffers: [.buffer(particles), viewport], into: &graph,
                indirect: pairing.dynamic.map { ($0.keys.buffer, $0.keys.drawOffset) })
        }
    }

    private static let particleStride = 2 * MemoryLayout<SIMD4<Float>>.stride
    private static let imageParticleVertices = 4

    private static func particleLimit(on device: any MTLDevice) -> Int { min(Int(UInt32.max), device.maxBufferLength / particleStride) }

    private static func validateImageTextures(_ images: [any MTLTexture], device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require(images.allSatisfy { image in image.device === device }, .sameDevice)
        _ = try images.map { image throws(RenderingError) in
            try RenderingError.require(image.textureType == .type2D, .textureType(image.textureType))
            try RenderingError.require(image.storageMode != .memoryless, .storageMode(image.storageMode))
            try RenderingError.require(!image.isFramebufferOnly && (image.usage.isEmpty || image.usage.contains(.shaderRead)), .textureUsage(image.usage))
        }
    }

    /// Last bitonic stage clears its direction mask, as both image blocks finish descending and no comparison crosses their boundary
    private static func sortImagePoints(
        _ images: [any MTLTexture], keys: ImageKeys, order: ImageOrder, minimumAlpha: Float, lattice: BufferBinding, bounds: BufferBinding, extent: SIMD2<Float>, into graph: inout PassGraph,
        groupWidth: UInt32
    ) throws(RenderingError) {
        let halfSlots = keys.halfSlots
        let stages = halfSlots.trailingZeroBitCount
        let ordering = try graph.scratch.allocate(SIMD4(UInt32(halfSlots), order.rawValue, UInt32(imageParticleVertices), groupWidth)).binding
        let threshold = try graph.scratch.allocate(SIMD4(extent.x, extent.y, minimumAlpha, 0)).binding
        let evaluate = ProceduralDispatch(
            "image_particle_keys", textures: images, buffers: [.buffer(keys.buffer), lattice, bounds, ordering, threshold], reads: images, writes: [keys.buffer],
            grid: MTLSize(width: 2 * halfSlots, height: 1, depth: 1))
        let passes = try (0..<stages).flatMap { stage in (0...stage).reversed().map { (stage, $0) } }.map { stage, step throws(RenderingError) in
            let directionMask = stage + 1 < stages ? UInt32(2) << stage : 0
            let comparator = try graph.scratch.allocate(SIMD2(UInt32(1) << step, directionMask)).binding
            return ProceduralDispatch(
                "descending_key_sort", textures: [], buffers: [.buffer(keys.buffer), comparator], reads: [keys.buffer], writes: [keys.buffer], grid: MTLSize(width: halfSlots, height: 1, depth: 1))
        }
        let coverageBindings: [BufferBinding] = [
            .buffer(keys.buffer), ordering, .buffer(keys.buffer, offset: keys.drawOffset), .buffer(keys.buffer, offset: keys.countsOffset), .buffer(keys.buffer, offset: keys.dispatchOffset)
        ]
        let publish = ProceduralDispatch("image_particle_coverage", textures: [], buffers: coverageBindings, reads: [keys.buffer], writes: [keys.buffer], grid: MTLSize(width: 1, height: 1, depth: 1))
        try ProceduralDispatch.encode([evaluate] + passes + [publish], into: &graph, label: "Image particle correspondence")
    }

    // --- [RIBBONS]

    public enum RibbonFlow: Sendable {
        case curl(scale: Float)
        case planar(normalizedVelocity: any MTLTexture)
        case volume(normalizedVelocity: any MTLTexture, minimum: SIMD3<Float>, maximum: SIMD3<Float>, camera: ViewportCamera)
    }

    public enum RibbonWidth: Sendable {
        /// A half-width measured in destination pixels, independent of camera zoom.
        case pixels(Float)
        /// A half-width measured in the volumetric field's world coordinates.
        case world(Float)
    }

    public enum RibbonStep: Sendable {
        case authored(seconds: Float)
        case elapsed(seconds: Double, maximumSeconds: Double)
    }

    private struct RibbonHistory: Sendable {
        let samples: any MTLBuffer
        let head: any MTLBuffer
    }

    public static func curlRibbons(
        destination: any MTLTexture, session: ComputeEffectSession, count: Int, halfWidth: RibbonWidth, step: RibbonStep, root: SIMD4<Float>, tip: SIMD4<Float>, flow: RibbonFlow,
        into graph: inout PassGraph, length: Int = 32, seed: UInt32 = 0
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        let pixels = SIMD2(Float(destination.width), Float(destination.height))
        let canvas = SIMD3(pixels.x, pixels.y, 0)
        let domain: (minimum: SIMD3<Float>, extent: SIMD3<Float>, velocity: (any MTLTexture)?, camera: ViewportCamera?, curlScale: Float) =
            switch flow {
            case .curl(let scale) where scale.isFinite && scale > 0: (.zero, canvas, nil, nil, scale)
            case .curl: throw RenderingError(.unmet(.parameters))
            case .planar(let velocity) where velocity.textureType != .type2D: throw RenderingError(.unmet(.textureType(velocity.textureType)))
            case .planar(let velocity) where ![.rg16Float, .rg32Float, .rgba16Float, .rgba32Float].contains(velocity.pixelFormat): throw RenderingError(.unmet(.pixelFormat(velocity.pixelFormat)))
            case .planar(let velocity): (.zero, canvas, velocity, nil, 0)
            case .volume(let velocity, _, _, _) where velocity.textureType != .type3D: throw RenderingError(.unmet(.textureType(velocity.textureType)))
            case .volume(let velocity, _, _, _) where ![.rgba16Float, .rgba32Float].contains(velocity.pixelFormat): throw RenderingError(.unmet(.pixelFormat(velocity.pixelFormat)))
            case .volume(let velocity, let minimum, let maximum, let camera) where (0..<3).allSatisfy({ axis in (maximum - minimum)[axis].isFinite && (maximum - minimum)[axis] > 0 }):
                (minimum, maximum - minimum, velocity, camera, 0)
            case .volume: throw RenderingError(.unmet(.parameters))
            }
        let volume = domain.camera != nil
        let width: (amount: Float, worldSpace: Bool) =
            switch halfWidth {
            case .pixels(let amount): (amount, false)
            case .world(let amount) where volume: (amount, true)
            case .world: throw RenderingError(.unmet(.parameters))
            }
        let interval: Float =
            switch step {
            case .authored(let seconds): seconds
            case .elapsed(let seconds, let maximum) where seconds.isFinite && seconds >= 0 && maximum.isFinite && maximum > 0: Float(min(seconds, maximum))
            case .elapsed: throw RenderingError(.unmet(.parameters))
            }
        let flowTextures = [domain.velocity].compactMap(\.self)
        let stride = 2 * MemoryLayout<SIMD4<Float>>.stride
        let capacity = min(Int(UInt32.max), device.maxBufferLength / stride)
        let verticesPerSegment = 6
        try RenderingError.require(destination.device === device && flowTextures.allSatisfy { texture in texture.device === device }, .sameDevice)
        try RenderingError.require(destination.textureType == .type2D, .textureType(destination.textureType))
        try RenderingError.require(destination.usage.contains(.renderTarget), .textureUsage(destination.usage))
        _ = try flowTextures.map { texture throws(RenderingError) in
            try RenderingError.require(texture.storageMode != .memoryless, .storageMode(texture.storageMode))
            try RenderingError.require(!texture.isFramebufferOnly && (texture.usage.isEmpty || texture.usage.contains(.shaderRead)), .textureUsage(texture.usage))
            try RenderingError.require(device.supports32BitFloatFiltering || [.rg16Float, .rgba16Float].contains(texture.pixelFormat), .pixelFormat(texture.pixelFormat))
        }
        try RenderingError.require(
            length > 1 && length <= min(capacity, Int(UInt32.max) / verticesPerSegment) && 1...(capacity / length) ~= count && width.amount.isFinite && width.amount > 0 && interval.isFinite
                && interval >= 0, .parameters)
        let drawOffset = MemoryLayout<SIMD4<UInt32>>.stride
        let shape = (domain.minimum, domain.extent, count, length, seed)
        let cache: RibbonHistory = try session.resources(of: RibbonHistory.self, for: shape, in: graph) { () throws(RenderingError) in
            let samples = try session.makeBuffer(length: count * length * stride, options: .storageModePrivate, label: "Ribbons.Samples")
            let head = try session.makeBuffer(length: drawOffset + MemoryLayout<MTLDrawPrimitivesIndirectArguments>.stride, options: .storageModeShared, label: "Ribbons.Head")
            unsafe head.contents().storeBytes(of: SIMD4<UInt32>.zero, as: SIMD4<UInt32>.self)
            unsafe head.contents().storeBytes(of: MTLDrawPrimitivesIndirectArguments(), toByteOffset: drawOffset, as: MTLDrawPrimitivesIndirectArguments.self)
            return RibbonHistory(samples: samples, head: head)
        }
        let settings = try graph.scratch.allocate(SIMD4(UInt32(length), seed, UInt32(count), UInt32(verticesPerSegment))).binding
        let ring: [BufferBinding] = [.buffer(cache.samples), .buffer(cache.head), settings]
        let constants: FunctionConstants = [0: .bool(domain.velocity != nil && !volume), 1: .bool(volume)]
        switch interval {
        case 0: break
        default:
            let integration = [SIMD4(domain.minimum, domain.curlScale), SIMD4(domain.extent, interval)]
            let bounds = try graph.scratch.allocate(integration.span).binding
            let advance = ProceduralDispatch(
                "curl_ribbons_step", textures: flowTextures, buffers: ring + [bounds], reads: [cache.head, cache.samples] + flowTextures, writes: [cache.samples],
                grid: MTLSize(width: count, height: 1, depth: 1))
            let turn = ProceduralDispatch(
                "curl_ribbons_advance", textures: [], buffers: [.buffer(cache.head), settings, .buffer(cache.head, offset: drawOffset)], reads: [cache.head], writes: [cache.head],
                grid: MTLSize(width: 1, height: 1, depth: 1))
            try ProceduralDispatch.encode([advance, turn], into: &graph, constants: constants)
        }
        let style = [SIMD4(pixels.x, pixels.y, width.amount, width.worldSpace ? 1 : 0), root, tip]
        let layout = try graph.scratch.allocate(style.span).binding
        let view = try domain.camera.map { camera throws(RenderingError) in try graph.scratch.allocate(camera.uniforms.span).binding }
        try draw(
            ("curl_ribbons", "curl_ribbons_ink"), destination: destination, vertices: (length - 1) * verticesPerSegment, instances: count, buffers: ring + [layout] + [view].compactMap(\.self),
            into: &graph, primitive: .triangle, constants: constants, indirect: (cache.head, drawOffset))
    }

    // --- [DRAWING]

    fileprivate static func draw(
        _ functions: (vertex: String, fragment: String), destination: any MTLTexture, vertices: Int, instances: Int, buffers: [BufferBinding], into graph: inout PassGraph,
        primitive: MTLPrimitiveType = .triangleStrip, constants: FunctionConstants = [:], indirect: (buffer: any MTLBuffer, offset: Int)? = nil
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try RenderingError.require(destination.device === device, .sameDevice)
        try RenderingError.require(destination.textureType == .type2D, .textureType(destination.textureType))
        try RenderingError.require(destination.usage.contains(.renderTarget), .textureUsage(destination.usage))
        let drawing: (any MTLRenderPipelineState, any MTL4ArgumentTable)? =
            switch instances {
            case 0: nil
            default:
                (
                    try EffectLibrary.additivePipeline(vertex: functions.vertex, fragment: functions.fragment, pixelFormat: destination.pixelFormat, device: device, constants: constants),
                    try graph.argumentTable(buffers: buffers)
                )
            }
        let descriptor = MTL4RenderPassDescriptor()
        let attachment = descriptor.colorAttachments[0]
        attachment?.texture = destination
        attachment?.loadAction = .clear
        attachment?.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        attachment?.storeAction = .store
        let usages = buffers.compactMap(\.allocation).map { PassResourceUsage(resource: $0, access: .read(stages: .vertex)) }
        let indirectUsage = indirect.map { PassResourceUsage(resource: $0.buffer, access: .read(stages: .vertex)) }
        try graph.renderPass(descriptor: descriptor, label: functions.vertex, usages: usages + [indirectUsage].compactMap(\.self)) { scope throws(RenderingError) in
            switch drawing {
            case nil: break
            case let (pipeline, table)?:
                scope.setRenderPipelineState(pipeline)
                scope.setArgumentTable(table, atStages: .vertex)
                switch indirect {
                case let arguments?: try scope.drawPrimitives(primitiveType: primitive, indirectBuffer: arguments.buffer, indirectOffset: arguments.offset)
                case nil: scope.drawPrimitives(primitiveType: primitive, vertexStart: 0, vertexCount: vertices, instanceCount: instances)
                }
            }
        }
    }
}
