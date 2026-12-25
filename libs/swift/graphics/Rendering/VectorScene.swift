internal import Algorithms
internal import Containers
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ShadingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct VectorPaint: Sendable {
    public let tint: SIMD4<Float>
    public let image: (any MTLTexture)?

    public init(_ tint: SIMD4<Float> = .one, image: (any MTLTexture)? = nil) {
        self.tint = tint
        self.image = image
    }

    fileprivate var record: VectorPaintRecord {
        ImageGPU.attach(
            VectorPaintRecord(
                image: .init(), frame: .init(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero)), tint: tint, focus: .zero, focusRadius: 0, sweep: 1, smoothness: 0, first: 0, count: 0, columns: 0,
                across: .transparentBlack, down: .transparentBlack, kind: image == nil ? .solid : .image, interpolation: .oklab, reserved: 0), [(\.image, image)])
    }
}

public struct VectorInk: Sendable {
    public let fillColor: SIMD4<Float>
    public let strokeColor: SIMD4<Float>
}

<<<<<<< rebuild
@MemberwiseInit(.public) public struct VectorCoverage: Sendable {
    public var samplesPerAxis: UInt32 = UInt32(VectorTileUniforms.defaultCoverageSamplesPerAxis)
    public var errorPixels: Float? = nil
||||||| base
public struct VectorCoverage: Sendable {
    public let samplesPerAxis: UInt32
    public let errorPixels: Float?

    public init(samplesPerAxis: UInt32 = UInt32(VectorTileUniforms.defaultCoverageSamplesPerAxis), errorPixels: Float? = nil) {
        self.samplesPerAxis = samplesPerAxis
        self.errorPixels = errorPixels
    }
=======
public struct VectorCoverage: Sendable {
    public let tolerance: Float

    public init(tolerance: Float = 0x1p-9) { self.tolerance = max(1 / Float(VectorView.pixelSteps), tolerance) }
}

extension VectorShape {
    static let none = UInt32(absentIndex)
}

extension VectorStroke {
    static func round(width: Float) -> Self {
        Self(
            width: width, offset: 0, miterLimit: 1, startTaper: 0, endTaper: 0, bristleWidth: 0, bristleLength: 0, dashPhase: 0, firstDash: 0, dashCount: 0, firstWidth: 0, widthCount: 0,
            startCap: .round, endCap: .round, join: .round, space: .path)
    }
}
>>>>>>> shaders

<<<<<<< rebuild
    var functionConstants: FunctionConstants {
        var constants = FunctionConstants()
        let samples = min(max(samplesPerAxis, 1), 64)
        constants[VectorTileUniforms.coverageSamplesPerAxisIndex] = samples == UInt32(VectorTileUniforms.defaultCoverageSamplesPerAxis) ? nil : .uint32(samples)
        constants[VectorTileUniforms.coverageErrorPixelsIndex] = errorPixels.map(FunctionConstantValue.float)
        return constants
||||||| base
    var functionConstants: FunctionConstants {
        var constants = FunctionConstants()
        constants[VectorTileUniforms.coverageSamplesPerAxisIndex] = samplesPerAxis == UInt32(VectorTileUniforms.defaultCoverageSamplesPerAxis) ? nil : .uint32(samplesPerAxis)
        constants[VectorTileUniforms.coverageErrorPixelsIndex] = errorPixels.map(FunctionConstantValue.float)
        return constants
=======
struct VectorRecords: Sendable {
    var curves: [VectorCurve] = []
    var contours: [VectorContour] = []
    var strokes: [VectorStroke] = []
    var shapes: [VectorShape] = []
    var paints: [VectorPaint] = []
    var bodies: [UInt32] = []

    mutating func append(points: [SIMD2<Float>], contours spans: [(count: UInt32, closed: Bool)]) -> UInt32 {
        let first = UInt32(curves.count)
        contours += spans.reductions(VectorContour(firstCurve: first, curveCount: 0, closed: 0, length: 0)) { previous, span in
            VectorContour(firstCurve: previous.firstCurve + previous.curveCount, curveCount: span.count, closed: span.closed ? 1 : 0, length: 0)
        }.dropFirst()
        curves += points.chunks(ofCount: 4).map { VectorCurve(start: $0[$0.startIndex], startControl: $0[$0.startIndex + 1], endControl: $0[$0.startIndex + 2], end: $0[$0.startIndex + 3]) }
        return first
    }

    mutating func append(stroke: VectorStroke) -> UInt32 { Self.push(stroke, onto: &strokes) }

    mutating func append(_ shape: VectorShape) -> UInt32 { Self.push(shape, onto: &shapes) }

    mutating func append(_ paint: VectorPaint) -> UInt32 { Self.push(paint, onto: &paints) }

    private static func push<Element>(_ element: Element, onto elements: inout [Element]) -> UInt32 {
        elements.append(element)
        return UInt32(elements.count - 1)
    }
}

private final class VectorArrangement: Sendable {
    let placements: [VectorPlacement]
    let storage: VectorStorage

    init(view: VectorView, records: VectorRecords) {
        var storage = VectorStorage()
        placements = Array(unsafeUninitializedCapacity: records.shapes.count) { buffer, count in
            unsafe records.shapes.withUnsafeBufferPointer { shapes in
                unsafe records.strokes.withUnsafeBufferPointer { strokes in
                    storage = unsafe shapes.indices.reduce(VectorStorage()) { before, index in
                        unsafe vector_arranged(view, shapes.baseAddress, strokes.baseAddress, buffer.baseAddress, before, UInt32(index))
                    }
                }
            }
            count = records.shapes.count
        }
        self.storage = storage
>>>>>>> shaders
    }
}

public final class VectorScene: Sendable {
    public let view: VectorView
    public let pathIndices: [Int]
    public let deduplicatedGeometryCount: Int
    let records: VectorRecords
    fileprivate let arrangement: VectorArrangement

    public var shapes: [VectorShape] { records.shapes }
    public var curves: [VectorCurve] { records.curves }
    var images: [any MTLTexture] { Array(records.paints.compactMap(\.image).uniqued(on: { ObjectIdentifier($0) })) }

    init(view: VectorView, records: VectorRecords, pathIndices: [Int], uniqueCount: Int) {
        self.view = view
        self.records = records
        self.pathIndices = pathIndices
        deduplicatedGeometryCount = uniqueCount
        arrangement = VectorArrangement(view: view, records: records)
    }

    private init(_ scene: VectorScene, view: VectorView, records: VectorRecords) {
        self.view = view
        self.records = records
        pathIndices = scene.pathIndices
        deduplicatedGeometryCount = scene.deduplicatedGeometryCount
        arrangement = scene.arrangement
    }

    public func path(at position: Int) -> VectorShape { records.shapes[Int(records.bodies[position])] }

    public func withCoverage(_ coverage: VectorCoverage) -> VectorScene {
        var updated = view
        updated.tolerance = coverage.tolerance
        return VectorScene(view: updated, records: records, pathIndices: pathIndices, uniqueCount: deduplicatedGeometryCount)
    }

    public func painted(
        background: SIMD4<Float>? = nil, _ transform: (_ pathIndex: Int, _ ink: VectorInk) -> (fill: VectorPaint, stroke: VectorPaint, blend: ShaderBlendMode)
    ) -> VectorScene {
        var updated = view
        updated.background = background ?? view.background
        let records = zip(pathIndices, records.bodies).reduce(into: records) { records, path in
            let body = Int(path.1)
            let fill = Int(records.shapes[body].paint)
            let line = records.shapes[body].over == VectorShape.none ? nil : Int(records.shapes[body].over)
            let stroke = line.map { Int(records.shapes[$0].paint) }
            let draw = transform(path.0, VectorInk(fillColor: records.paints[fill].tint, strokeColor: stroke.map { records.paints[$0].tint } ?? .zero))
            records.paints[fill] = draw.fill
            records.shapes[body].blendMode = UInt16(draw.blend.rawValue)
            switch (line, stroke) {
            case (let line?, let stroke?):
                records.shapes[line].blendMode = UInt16(draw.blend.rawValue)
                records.paints[stroke] = draw.stroke
            default: ()
            }
        }
        return VectorScene(self, view: updated, records: records)
    }

    func match(_ target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(target.width == view.width && target.height == view.height, .matchingExtent)
        try RenderingError.require(images.allSatisfy { $0.usage.isEmpty || $0.usage.contains(.shaderRead) }, .textureUsage(.shaderRead))
        try ImageGPU.match(images, target)
    }

    func prefersRaster(_ target: any MTLTexture) -> Bool { target.usage.contains(.renderTarget) && !target.usage.contains(.shaderWrite) }

    public func makeBuffers(frameRing: FrameRing, pipelineLibrary: PipelineLibrary) async throws(RenderingError) -> VectorSceneBuffers {
        try await frameRing.vectors.prepared(for: self, library: pipelineLibrary, ring: frameRing)
    }
}

public struct VectorSceneBuffers: Sendable {
    let outlines: VectorOutlineBuffers
    fileprivate let paint: VectorPaintBuffers
    let scene: VectorScene
    let owner: FrameHistory

    var resolveBuffers: [any MTLBuffer] {
        [paint.view, paint.shapes, outlines.placements, outlines.tiles, outlines.segments, paint.bins, paint.references, paint.paints, paint.stops, paint.meshPoints, paint.meshHulls]
    }

    public var reads: [PassResourceUsage] {
        resolveBuffers.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } + scene.images.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
    }

    public func bindResolve(output: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) -> any MTL4ArgumentTable {
        try RenderingError.require(graph.history === owner, .sameQueue)
        try scene.match(output)
        scene.images.forEach { graph.residency.retain($0) }
        return try graph.argumentTable(buffers: resolveBuffers.map { .buffer($0) }, textures: [output])
    }
}

struct VectorOutlineBuffers: Sendable {
    fileprivate let arrangement: VectorArrangement
    fileprivate let tolerance: Float
    let capacity: UInt32
    let curves: any MTLBuffer
    let placements: any MTLBuffer
    let tiles: any MTLBuffer
    let segments: any MTLBuffer
}

private struct VectorPaintBuffers: Sendable {
    let view: any MTLBuffer
    let shapes: any MTLBuffer
    let paints: any MTLBuffer
    let stops: any MTLBuffer
    let meshPoints: any MTLBuffer
    let meshHulls: any MTLBuffer
    let bins: any MTLBuffer
    let references: any MTLBuffer
}

actor VectorPreparation {
    private let device: any MTLDevice
    private weak var lastScene: VectorScene?
    private var last: VectorSceneBuffers?
    private var outlines: VectorOutlineBuffers?

    init(device: any MTLDevice) { self.device = device }

    func prepared(for scene: VectorScene, library: PipelineLibrary, ring: FrameRing) async throws(RenderingError) -> VectorSceneBuffers {
        switch last {
        case let held? where lastScene === scene: return held
        default:
<<<<<<< rebuild
            let vertices: any MTLBuffer
            let spans: any MTLBuffer
            let clips: any MTLBuffer
            switch last {
            case let held? where held.tiles === scene.tiles: (vertices, spans, clips) = (held.buffers.points, held.buffers.clipSpans, held.buffers.clips)
            default:
                vertices = try points.value(forKey: scene.points) { () throws(RenderingError) in try device.buffer(copying: scene.points.span, label: "VectorPoints") }
                spans = try device.buffer(copying: scene.spans.span, label: "VectorClipSpans")
                clips = try device.buffer(copying: scene.clips.span, label: "VectorClips")
            }
            let result = VectorGeometryBuffers(
                uniforms: try device.buffer(copying: scene.uniforms, label: "VectorUniforms"), primitives: try device.buffer(copying: scene.primitives.span, label: "VectorPrimitives"),
                points: vertices, clipSpans: spans, clips: clips)
            last = (scene.tiles, result)
||||||| base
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
=======
            let outlined = try await outlined(scene, library: library, ring: ring)
            let result = VectorSceneBuffers(outlines: outlined, paint: try await painted(scene, outlines: outlined, library: library, ring: ring), scene: scene, owner: ring.history)
            last = result
>>>>>>> shaders
            lastScene = scene
            return result
        }
    }

<<<<<<< rebuild
    func binned(for scene: VectorScene, library: PipelineLibrary, owner: FrameHistory) async throws(RenderingError) -> VectorSceneBuffers {
        let geometry = try raster(for: scene)
        let tiles: VectorTileBuffers
        switch bins[scene.tiles] {
        case let cached?: tiles = cached
        case nil:
            let pipeline = try await library.pipeline(for: ComputeRequest("vector_tile_bins"))
            tiles = try bins.value(forKey: scene.tiles) { () throws(RenderingError) in try scene.tiles.build(uniforms: geometry.uniforms, pipeline: pipeline) }
||||||| base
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
=======
    private func outlined(_ scene: VectorScene, library: PipelineLibrary, ring: FrameRing) async throws(RenderingError) -> VectorOutlineBuffers {
        switch outlines {
        case let held? where held.arrangement === scene.arrangement && held.tolerance == scene.view.tolerance: return held
        default:
            let records = scene.records
            let storage = scene.arrangement.storage
            try RenderingError.require(vector_drawable(scene.view, storage), .parameters)
            func pipeline(_ name: String) async throws(RenderingError) -> any MTLComputePipelineState {
                try await library.computePipeline(functionName: name, reflection: PipelineLibrary.bindingReflection)
            }
            let shapes = try device.buffer(copying: records.shapes.span, label: "VectorShapes")
            let placements = try device.buffer(copying: scene.arrangement.placements.span, label: "VectorPlacements")
            let curves = try device.buffer(copying: records.curves.span, label: "VectorCurves")
            let contours = try device.buffer(copying: records.contours.span, label: "VectorContours")
            let strokes = try device.buffer(copying: records.strokes.span, label: "VectorStrokes")
            let stations = try device.buffer(of: VectorStation.self, count: max(records.curves.count, 1), label: "VectorStations")
            let tiles = try device.buffer(of: VectorTile.self, count: Int(storage.tiles) + 1, options: .storageModeShared, label: "VectorTiles")
            let unused = try device.buffer(of: VectorWidth.self, count: 1, label: "VectorUnusedTables")

            func traced(into segments: any MTLBuffer, capacity: UInt32) async throws(RenderingError) -> Pass {
                var view = scene.view
                view.segmentCapacity = capacity
                return Pass(
                    pipeline: try await pipeline("vector_segments"),
                    bindings: [
                        .buffer(0): .buffer(try device.buffer(copying: view, label: "VectorView")), .buffer(1): .buffer(shapes), .buffer(2): .buffer(placements), .buffer(3): .buffer(tiles),
                        .buffer(4): .buffer(segments), .buffer(5): .buffer(curves), .buffer(6): .buffer(contours), .buffer(7): .buffer(stations), .buffer(8): .buffer(strokes),
                        .buffer(9): .buffer(unused), .buffer(10): .buffer(unused)
                    ], grid: .threads(MTLSize(width: Int(storage.curves), height: 1, depth: 1)))
            }

            func rows(_ name: String, _ bindings: [Pass.Binding: Pass.Argument], count: Int) async throws(RenderingError) -> Pass {
                let state = try await pipeline(name)
                return Pass(
                    pipeline: state, bindings: bindings,
                    grid: .threadgroups(MTLSize(width: count, height: 1, depth: 1), threadsPerThreadgroup: state.requiredThreadsPerThreadgroup))
            }

            func ran(_ passes: [Pass], _ label: String) async throws(RenderingError) {
                let submission = try await ring.submit(label: label) { graph throws(RenderingError) in try graph.encode(passes) }
                _ = try await ring.awaitCompletion(submission)
            }

            let cleared = Pass.fill(tiles, range: 0..<tiles.length, value: 0)
            let counting =
                storage.curves == 0
                ? [cleared]
                : [
                    cleared, try await rows("vector_measure", [.buffer(0): .buffer(contours), .buffer(1): .buffer(curves), .buffer(2): .buffer(stations)], count: records.contours.count),
                    try await traced(into: unused, capacity: 0),
                    try await rows("vector_tiles", [.buffer(2): .buffer(placements), .buffer(3): .buffer(tiles)], count: records.shapes.count)
                ]
            try await ran(counting, "VectorCounts")
            let used = unsafe tiles.contents().load(fromByteOffset: MemoryLayout<VectorTile>.offset(of: \.first) ?? 0, as: UInt32.self)
            let capacity = max(used, 1)
            let segments = try device.buffer(of: VectorTileSegment.self, count: Int(capacity), label: "VectorSegments")
            try await ran(used == 0 ? [] : [try await traced(into: segments, capacity: capacity)], "VectorSegments")
            let result = VectorOutlineBuffers(
                arrangement: scene.arrangement, tolerance: scene.view.tolerance, capacity: capacity, curves: curves, placements: placements, tiles: tiles, segments: segments)
            outlines = result
            return result
>>>>>>> shaders
        }
    }

    private func painted(_ scene: VectorScene, outlines: VectorOutlineBuffers, library: PipelineLibrary, ring: FrameRing) async throws(RenderingError) -> VectorPaintBuffers {
        let grid = scene.view.tileGrid
        let pipeline = try await library.computePipeline(functionName: "vector_tile_bins", reflection: PipelineLibrary.bindingReflection)
        var view = scene.view
        view.segmentCapacity = outlines.capacity
        let paints = scene.records.paints.map(\.record)
        let buffers = VectorPaintBuffers(
            view: try device.buffer(copying: view, label: "VectorView"), shapes: try device.buffer(copying: scene.records.shapes.span, label: "VectorShapes"),
            paints: try device.buffer(copying: paints.span, label: "VectorPaints"), stops: try device.buffer(of: VectorGradientStop.self, count: 1, label: "VectorStops"),
            meshPoints: try device.buffer(of: VectorMeshPoint.self, count: 1, label: "VectorMeshPoints"),
            meshHulls: try device.buffer(of: SIMD4<Float>.self, count: 1, label: "VectorMeshHulls"),
            bins: try device.buffer(of: VectorTileBin.self, count: Int(grid.x) * Int(grid.y), label: "VectorTileBins"),
            references: try device.buffer(of: VectorTileReference.self, count: Int(max(scene.arrangement.storage.references, 1)), label: "VectorTileReferences"))
        let crossing = try await library.computePipeline(functionName: "vector_tile_rows", reflection: PipelineLibrary.bindingReflection)
        let rows = try device.buffer(of: VectorTileRow.self, count: Int(grid.y), label: "VectorTileRows")
        let rowShapes = try device.buffer(of: UInt32.self, count: Int(max(scene.arrangement.storage.rowShapes, 1)), label: "VectorRowShapes")
        let shared: [Pass.Binding: Pass.Argument] = [
            .buffer(0): .buffer(buffers.view), .buffer(1): .buffer(buffers.shapes), .buffer(2): .buffer(outlines.placements), .buffer(8): .buffer(rows), .buffer(9): .buffer(rowShapes)
        ]
        let tiled: [Pass.Binding: Pass.Argument] = [
            .buffer(3): .buffer(outlines.tiles), .buffer(5): .buffer(buffers.bins), .buffer(6): .buffer(buffers.references), .buffer(7): .buffer(buffers.paints)
        ]
        let row = pipeline.requiredThreadsPerThreadgroup
        let passes = [
            Pass(pipeline: crossing, bindings: shared, grid: .threadgroups(MTLSize(width: Int(grid.y), height: 1, depth: 1), threadsPerThreadgroup: crossing.requiredThreadsPerThreadgroup)),
            Pass(
                pipeline: pipeline, bindings: shared.merging(tiled) { first, _ in first },
                grid: .threadgroups(MTLSize(width: 1 + (Int(grid.x) - 1) / row.width, height: Int(grid.y), depth: 1), threadsPerThreadgroup: row))
        ]
        let submission = try await ring.submit(label: "VectorTileBins") { graph throws(RenderingError) in try graph.encode(passes) }
        _ = try await ring.awaitCompletion(submission)
        return buffers
    }
}
