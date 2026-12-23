internal import Algorithms
internal import Containers
@unsafe @preconcurrency public import Metal
public import ShadingLayout
internal import Synchronization
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct VectorPaint: Sendable {
    public let tint: SIMD4<Float>
    public let image: (any MTLTexture)?

    public init(_ tint: SIMD4<Float> = .one, image: (any MTLTexture)? = nil) {
        self.tint = tint
        self.image = image
    }
}

public struct VectorCoverage: Sendable {
    public let samplesPerAxis: UInt32
    public let errorPixels: Float?

    public init(samplesPerAxis: UInt32 = UInt32(VectorTileUniforms.defaultCoverageSamplesPerAxis), errorPixels: Float? = nil) {
        self.samplesPerAxis = samplesPerAxis
        self.errorPixels = errorPixels
    }

    var functionConstants: FunctionConstants {
        var constants = FunctionConstants()
        constants[VectorTileUniforms.coverageSamplesPerAxisIndex] = samplesPerAxis == UInt32(VectorTileUniforms.defaultCoverageSamplesPerAxis) ? nil : .uint32(samplesPerAxis)
        constants[VectorTileUniforms.coverageErrorPixelsIndex] = errorPixels.map(FunctionConstantValue.float)
        return constants
    }
}

public final class VectorScene: Sendable {
    public let uniforms: VectorTileUniforms
    public let primitives: [VectorPrimitive]
    public let pathIndices: [Int]
    public let points: [Point16]
    public let deduplicatedGeometryCount: Int
    public let coverage: VectorCoverage
    fileprivate let spans: [VectorClipSpan]
    fileprivate let clips: [VectorClipRecord]
    fileprivate let tiles: VectorTiles
    let images: [any MTLTexture]

    init(
        uniforms: VectorTileUniforms, primitives: [VectorPrimitive], pathIndices: [Int], points: [Point16], spans: [VectorClipSpan], clips: [VectorClipRecord], uniqueCount: Int,
        coverage: VectorCoverage
    ) {
        self.images = []
        self.uniforms = uniforms
        self.primitives = primitives
        self.pathIndices = pathIndices
        self.points = points
        self.spans = spans
        self.clips = clips
        self.deduplicatedGeometryCount = uniqueCount
        self.coverage = coverage
        self.tiles = VectorTiles(grid: uniforms.tileGrid, ranges: primitives.map { VectorTileRange(bounds: $0.bounds, strokeWidth: $0.strokeWidth, uniforms: uniforms) })
    }

    private init(_ scene: VectorScene, coverage: VectorCoverage, background: SIMD4<Float>? = nil, primitives: [VectorPrimitive]? = nil, images: [any MTLTexture]? = nil) {
        var updated = scene.uniforms
        updated.backgroundColor = background ?? scene.uniforms.backgroundColor
        uniforms = updated
        pathIndices = scene.pathIndices
        points = scene.points
        spans = scene.spans
        clips = scene.clips
        deduplicatedGeometryCount = scene.deduplicatedGeometryCount
        self.coverage = coverage
        tiles = scene.tiles
        self.primitives = primitives ?? scene.primitives
        self.images = images ?? scene.images
    }

    public func withCoverage(_ coverage: VectorCoverage) -> VectorScene { VectorScene(self, coverage: coverage) }

    public func painted(
        background: SIMD4<Float>? = nil, _ transform: (_ pathIndex: Int, _ primitive: VectorPrimitive) -> (fill: VectorPaint, stroke: VectorPaint, blend: ShaderBlendMode)
    ) -> VectorScene {
        let draws = zip(pathIndices, primitives).map { index, primitive in transform(index, primitive) }
        let images = Array(draws.flatMap { [$0.fill.image, $0.stroke.image].compactMap(\.self) }.uniqued(on: { ObjectIdentifier($0) }))
        let primitives = zip(self.primitives, draws).map { primitive, draw in
            var result = ImageGPU.attach(primitive, [(\.fillImage, draw.fill.image), (\.strokeImage, draw.stroke.image)])
            result.fillColor = draw.fill.tint
            result.strokeColor = draw.stroke.tint
            result.blendMode = UInt16(draw.blend.rawValue)
            return result
        }
        return VectorScene(self, coverage: coverage, background: background, primitives: primitives, images: images)
    }

    func match(_ target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(target.width == uniforms.viewportWidth && target.height == uniforms.viewportHeight, .matchingExtent)
        try RenderingError.require(images.allSatisfy { $0.usage.isEmpty || $0.usage.contains(.shaderRead) }, .textureUsage(.shaderRead))
        try ImageGPU.match(images, target)
    }

    func prefersRaster(_ target: any MTLTexture) -> Bool {
        target.usage.contains(.renderTarget) && (!target.usage.contains(.shaderWrite) || tiles.byteCount > UInt128(min(target.allocatedSize, target.device.maxBufferLength)))
    }

    public func makeBuffers(frameRing: FrameRing, pipelineLibrary: PipelineLibrary) async throws(RenderingError) -> VectorSceneBuffers {
        try await frameRing.vectors.binned(for: self, library: pipelineLibrary, owner: frameRing.history)
    }
}

public struct VectorSceneBuffers: Sendable {
    let geometry: VectorGeometryBuffers
    fileprivate let tiles: VectorTileBuffers
    let scene: VectorScene
    let owner: FrameHistory

    var resolveBuffers: [any MTLBuffer] { [geometry.uniforms, geometry.primitives, geometry.points, tiles.bins, tiles.indices, geometry.clipSpans, geometry.clips] }

    public var reads: [PassResourceUsage] {
        resolveBuffers.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } + scene.images.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
    }

    public func bindResolve(output: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) -> any MTL4ArgumentTable {
        try RenderingError.require(graph.history === owner, .sameQueue)
        try scene.match(output)
        try tiles.encode(into: &graph)
        scene.images.forEach { graph.residency.retain($0) }
        return try graph.argumentTable(buffers: resolveBuffers.map { .buffer($0) }, textures: [output])
    }
}

struct VectorGeometryBuffers: Sendable {
    let uniforms: any MTLBuffer
    let primitives: any MTLBuffer
    let points: any MTLBuffer
    let clipSpans: any MTLBuffer
    let clips: any MTLBuffer
}

private final class VectorTileBuffers: Sendable {
    let bins: any MTLBuffer
    let indices: any MTLBuffer
    private let pass: Pass
    private let submitted = Mutex<UInt64?>(nil)

    init(bins: any MTLBuffer, indices: any MTLBuffer, pass: Pass) {
        self.bins = bins
        self.indices = indices
        self.pass = pass
    }

    func encode(into graph: inout PassGraph) throws(RenderingError) {
        let revision = graph.history.revision
        switch submitted.withLock({ $0 }) {
        case revision: ()
        default:
            let recorded: @Sendable () -> Void = { [self] in submitted.withLock { $0 = revision } }
            try graph.prepare(bins, onSubmission: recorded) { graph throws(RenderingError) in try graph.encode(pass) }
        }
    }
}

private final class VectorTiles: Hashable, Sendable {
    let grid: SIMD2<UInt32>
    let ranges: [VectorTileRange]
    let indexCount: UInt128

    init(grid: SIMD2<UInt32>, ranges: [VectorTileRange]) {
        self.grid = grid
        self.ranges = ranges
        indexCount = max(1, ranges.reduce(UInt128.zero) { count, range in count + UInt128(UInt64(range.extent.x) * UInt64(range.extent.y)) })
    }

    var tileCount: UInt64 { UInt64(grid.x) * UInt64(grid.y) }
    var byteCount: UInt128 { UInt128(tileCount) * UInt128(MemoryLayout<VectorTileBin>.stride) + indexCount * UInt128(MemoryLayout<UInt32>.stride) }

    static func == (lhs: VectorTiles, rhs: VectorTiles) -> Bool {
        lhs === rhs || (lhs.grid == rhs.grid && lhs.ranges.elementsEqual(rhs.ranges) { left, right in left.first == right.first && left.extent == right.extent })
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(grid)
        hasher.combine(indexCount)
        hasher.combine(ranges.count)
    }

    func build(uniforms: any MTLBuffer, pipeline: any MTLComputePipelineState) throws(RenderingError) -> VectorTileBuffers {
        let device = uniforms.device
        let tileLimit = min(UInt64(UInt32.max), UInt64(device.maxBufferLength / MemoryLayout<VectorTileBin>.stride))
        try RenderingError.require(tileCount <= tileLimit, .capacity(Int(clamping: tileCount), limit: Int(clamping: tileLimit)))
        let stride = MemoryLayout<UInt32>.stride
        let indexLimit = min(Int(UInt32.max), device.maxBufferLength / stride)
        try RenderingError.require(indexCount <= UInt128(indexLimit), .capacity(Int(clamping: indexCount), limit: indexLimit))
        let rangeBuffer = try device.buffer(copying: ranges.span, label: "VectorTileRanges")
        let tileBinBuffer = try device.buffer(of: VectorTileBin.self, count: Int(tileCount), options: .storageModePrivate, label: "VectorTileBins")
        let tilePrimitiveBuffer = try device.buffer(of: UInt32.self, count: Int(indexCount), options: .storageModePrivate, label: "VectorTilePrimitives")
        let required = MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1)
        let spans = MTLSize(width: 1 + (Int(grid.x) - 1) / required.width, height: Int(grid.y), depth: 1)

        let pass = Pass(
            pipeline: pipeline, bindings: [.buffer(0): .buffer(uniforms), .buffer(1): .buffer(rangeBuffer), .buffer(2): .buffer(tileBinBuffer), .buffer(3): .buffer(tilePrimitiveBuffer)],
            grid: .threadgroups(spans, threadsPerThreadgroup: required))
        return VectorTileBuffers(bins: tileBinBuffer, indices: tilePrimitiveBuffer, pass: pass)
    }
}

actor VectorPreparation {
    private let device: any MTLDevice
    private weak var lastScene: VectorScene?
    private var last: (tiles: VectorTiles, buffers: VectorGeometryBuffers)?
    private var points: BoundedCache<[Point16], any MTLBuffer>
    private var bins: BoundedCache<VectorTiles, VectorTileBuffers>

    init(device: any MTLDevice, depth: RingDepth) {
        self.device = device
        points = .init(capacity: depth.rawValue, costLimit: device.maxBufferLength) { _, buffer in (buffer.allocatedSize, false) }
        bins = .init(capacity: depth.rawValue, costLimit: device.maxBufferLength) { _, tables in (tables.bins.allocatedSize + tables.indices.allocatedSize, false) }
    }

    func raster(for scene: VectorScene) throws(RenderingError) -> VectorGeometryBuffers {
        switch last {
        case let held? where lastScene === scene: return held.buffers
        default:
            let vertices: any MTLBuffer
            let spans: any MTLBuffer
            let clips: any MTLBuffer
            switch last {
            case let held? where held.tiles === scene.tiles: (vertices, spans, clips) = (held.buffers.points, held.buffers.clipSpans, held.buffers.clips)
            default:
                switch points.touch(scene.points) {
                case let held?: vertices = held
                case nil:
                    vertices = try device.buffer(copying: scene.points.span, label: "VectorPoints")
                    points.insert(vertices, forKey: scene.points)
                }
                spans = try device.buffer(copying: scene.spans.span, label: "VectorClipSpans")
                clips = try device.buffer(copying: scene.clips.span, label: "VectorClips")
            }
            let result = VectorGeometryBuffers(
                uniforms: try device.buffer(copying: scene.uniforms, label: "VectorUniforms"), primitives: try device.buffer(copying: scene.primitives.span, label: "VectorPrimitives"),
                points: vertices, clipSpans: spans, clips: clips)
            last = (scene.tiles, result)
            lastScene = scene
            return result
        }
    }

    func binned(for scene: VectorScene, library: PipelineLibrary, owner: FrameHistory) async throws(RenderingError) -> VectorSceneBuffers {
        let geometry = try raster(for: scene)
        let tiles: VectorTileBuffers
        switch bins.touch(scene.tiles) {
        case let cached?: tiles = cached
        case nil:
            let pipeline = try await library.computePipeline(functionName: "vector_tile_bins", reflection: PipelineLibrary.bindingReflection)
            switch bins.touch(scene.tiles) {
            case let cached?: tiles = cached
            case nil:
                tiles = try scene.tiles.build(uniforms: geometry.uniforms, pipeline: pipeline)
                bins.insert(tiles, forKey: scene.tiles)
            }
        }
        return VectorSceneBuffers(geometry: geometry, tiles: tiles, scene: scene, owner: owner)
    }
}
