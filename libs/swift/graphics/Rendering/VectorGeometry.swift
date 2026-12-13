internal import Algorithms
internal import Containers
internal import Dispatch
internal import Foundation
@unsafe @preconcurrency public import Metal
public import ShadingLayout
internal import Synchronization
public import VectorLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

extension ShaderBlendMode: @retroactive CaseIterable { public static let allCases = Array(sequence(first: Self.normal) { mode in Self(rawValue: mode.rawValue + 1) }) }

// --- [MODELS] --------------------------------------------------------------------------

public struct Point16: Hashable, BitwiseCopyable, Sendable {
    public let packed: UInt32

    public var x: UInt16 { UInt16(packed & 0x7FFF) }
    public var y: UInt16 { UInt16((packed >> 16) & 0x7FFF) }
    public var isCurve: Bool { (packed & 0x8000) != 0 }

    public init(x: UInt16, y: UInt16, isCurve: Bool) {
        let clampedX = UInt32(min(x, 0x7FFF))
        let clampedY = UInt32(min(y, 0x7FFF))
        let curveBit: UInt32 = isCurve ? 0x8000 : 0
        self.packed = clampedX | curveBit | (clampedY << 16)
    }

    public init(point: SIMD2<Float>, origin: SIMD2<Float>, inverseExtent: SIMD2<Float>, isCurve: Bool) {
        let normalized = simd_clamp((point - origin) * inverseExtent, SIMD2<Float>(repeating: 0), SIMD2<Float>(repeating: 1))
        let quantizedX = UInt16((normalized.x * Float(0x7FFF)).rounded())
        let quantizedY = UInt16((normalized.y * Float(0x7FFF)).rounded())
        self.init(x: quantizedX, y: quantizedY, isCurve: isCurve)
    }
}

public enum VectorSegment: Equatable, Sendable {
    case line(SIMD2<Float>, SIMD2<Float>)
    case quadratic(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)
    case cubic(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)
}

public struct VectorClip: Equatable, Sendable {
    public let segments: [VectorSegment]
    public let fillRule: VectorFillRule
    public let opacity: Float

    public init(segments: [VectorSegment], fillRule: VectorFillRule = .nonZero, opacity: Float = 1) {
        self.segments = segments
        self.fillRule = fillRule
        self.opacity = opacity.isFinite ? min(max(opacity, 0), 1) : 0
    }
}

private struct VectorClipDescriptor: Hashable, Sendable {
    let bounds: SIMD4<Float>
    let moleculeOffset: UInt32
    let quadCount: UInt32
    let fillRule: VectorFillRule
    let opacity: Float

    var abiClip: VectorClipRecord { VectorClipRecord(bounds: bounds, moleculeOffset: moleculeOffset, quadCount: quadCount, fillRule: fillRule, opacity: opacity) }
}

public struct VectorPath: Equatable, Sendable {
    public let segments: [VectorSegment]
    public let fillColor: SIMD4<Float>
    public let strokeColor: SIMD4<Float>
    public let strokeWidth: Float
    public let fillRule: VectorFillRule
    public let blendMode: ShaderBlendMode
    public let clips: [VectorClip]

    public init(
        segments: [VectorSegment], fillColor: SIMD4<Float>, strokeColor: SIMD4<Float> = .zero, strokeWidth: Float = 0, fillRule: VectorFillRule = .nonZero, blendMode: ShaderBlendMode = .normal,
        clips: [VectorClip] = []
    ) {
        self.segments = segments
        self.fillColor = fillColor
        self.strokeColor = strokeColor
        self.strokeWidth = strokeWidth
        self.fillRule = fillRule
        self.blendMode = blendMode
        self.clips = clips
    }
}

public struct VectorPrimitiveDescriptor: Hashable, Sendable {
    public let bounds: SIMD4<Float>
    public let fillColor: SIMD4<Float>
    public let strokeColor: SIMD4<Float>
    public let moleculeOffset: UInt32
    public let quadCount: UInt32
    public let strokeWidth: Float
    public let fillRule: VectorFillRule
    public let blendMode: ShaderBlendMode
    public let geometryDigest: UInt64
    fileprivate let clips: [VectorClipDescriptor]
}

public struct VectorSceneBuffers: Sendable {
    public let uniformBuffer: any MTLBuffer
    public let primitiveBuffer: any MTLBuffer
    public let moleculeBuffer: any MTLBuffer
    public let tileBinBuffer: any MTLBuffer
    public let tilePrimitiveBuffer: any MTLBuffer
    public let clipSpanBuffer: any MTLBuffer
    public let clipBuffer: any MTLBuffer
    public let tileGridSize: MTLSize
    public let viewportSize: MTLSize
    public let primitiveCount: Int

    var resolveBuffers: [any MTLBuffer] { [uniformBuffer, primitiveBuffer, moleculeBuffer, tileBinBuffer, tilePrimitiveBuffer, clipSpanBuffer, clipBuffer] }

    public func bindResolve(output: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) -> any MTL4ArgumentTable {
        switch (output.width, output.height) {
        case (viewportSize.width, viewportSize.height): try VectorGeometry.bindBuffers(resolveBuffers, into: &graph, output: output)
        default: throw .init(.unmet(.matchingExtent))
        }
    }
}

struct VectorGeometryBuffers: Sendable {
    let uniforms: any MTLBuffer
    let primitives: any MTLBuffer
    let molecules: any MTLBuffer
    let clipSpans: any MTLBuffer
    let clips: any MTLBuffer
}

public struct VectorSceneData: Hashable, Sendable {
    public let viewportWidth: UInt32
    public let viewportHeight: UInt32
    public let tileSize: UInt32
    public let backgroundColor: SIMD4<Float>
    public let primitives: [VectorPrimitiveDescriptor]
    public let molecules: [Point16]
    public let deduplicatedGeometryCount: Int
    private let hash: Int

    fileprivate init(
        viewportWidth: UInt32, viewportHeight: UInt32, tileSize: UInt32, backgroundColor: SIMD4<Float>, primitives: [VectorPrimitiveDescriptor], molecules: [Point16], deduplicatedGeometryCount: Int
    ) {
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.tileSize = tileSize
        self.backgroundColor = backgroundColor
        self.primitives = primitives
        self.molecules = molecules
        self.deduplicatedGeometryCount = deduplicatedGeometryCount
        var hasher = Hasher()
        hasher.combine(viewportWidth)
        hasher.combine(viewportHeight)
        hasher.combine(tileSize)
        hasher.combine(backgroundColor)
        hasher.combine(primitives)
        hasher.combine(molecules)
        hash = hasher.finalize()
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(hash) }

    public var tilesX: UInt32 { (viewportWidth - 1) / tileSize + 1 }

    public var tilesY: UInt32 { (viewportHeight - 1) / tileSize + 1 }

    func makeGeometryBuffers(device: any MTLDevice) throws(RenderingError) -> VectorGeometryBuffers {
        let primitiveCount: UInt32 =
            switch UInt32(exactly: primitives.count) {
            case let count?: count
            case nil: throw .init(.unmet(.capacity(primitives.count, limit: Int(UInt32.max))))
            }
        let uniforms = VectorTileUniforms(backgroundColor: backgroundColor, viewportWidth: viewportWidth, viewportHeight: viewportHeight, tileSize: tileSize, primitiveCount: primitiveCount)
        let abiPrimitives = primitives.map { descriptor in
            VectorPrimitive(
                bounds: descriptor.bounds, fillColor: descriptor.fillColor, strokeColor: descriptor.strokeColor, moleculeOffset: descriptor.moleculeOffset, quadCount: descriptor.quadCount,
                strokeWidth: descriptor.strokeWidth, fillRule: descriptor.fillRule, blendMode: UInt16(descriptor.blendMode.rawValue))
        }
        let clipCount = primitives.reduce(0) { total, primitive in total + primitive.clips.count }
        let clipLimit = min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<VectorClipRecord>.stride)
        try RenderingError.require(clipCount <= clipLimit, .capacity(clipCount, limit: clipLimit))
        var spans: [VectorClipSpan] = []
        var clips: [VectorClipRecord] = []
        spans.reserveCapacity(primitives.count)
        clips.reserveCapacity(clipCount)
        primitives.forEach { primitive in
            spans.append(VectorClipSpan(offset: UInt32(clips.count), count: UInt32(primitive.clips.count)))
            clips.append(contentsOf: primitive.clips.lazy.map(\.abiClip))
        }

        return VectorGeometryBuffers(
            uniforms: try VectorGeometry.makeSharedBuffer(device: device, value: uniforms, label: "VectorUniforms"),
            primitives: try VectorGeometry.makeSharedBuffer(device: device, array: abiPrimitives, label: "VectorPrimitives"),
            molecules: try VectorGeometry.makeSharedBuffer(device: device, array: molecules, label: "VectorMolecules"),
            clipSpans: try VectorGeometry.makeSharedBuffer(device: device, array: spans, label: "VectorClipSpans"),
            clips: try VectorGeometry.makeSharedBuffer(device: device, array: clips, label: "VectorClips"))
    }

    public func makeBuffers(frameRing: FrameRing, pipelineLibrary: PipelineLibrary) async throws(RenderingError) -> VectorSceneBuffers {
        try await makeBuffers(frameRing: frameRing, pipelineLibrary: pipelineLibrary, geometry: makeGeometryBuffers(device: frameRing.device))
    }

    func makeBuffers(frameRing: FrameRing, pipelineLibrary: PipelineLibrary, geometry: VectorGeometryBuffers) async throws(RenderingError) -> VectorSceneBuffers {
        let device = frameRing.device
        let tileCount = UInt64(tilesX) * UInt64(tilesY)
        let tileLimit = min(UInt64(UInt32.max), UInt64(device.maxBufferLength / MemoryLayout<VectorTileBin>.stride))
        try RenderingError.require((1...tileLimit).contains(tileCount), .capacity(Int(clamping: tileCount), limit: Int(clamping: tileLimit)))
        let tileBinBuffer = try VectorGeometry.makeSharedBuffer(device: device, length: Int(tileCount) * MemoryLayout<VectorTileBin>.stride, label: "VectorTileBins")
        let baseBuffers = [geometry.uniforms, geometry.primitives, geometry.molecules, tileBinBuffer]

        let count = try await pipelineLibrary.computePipeline(functionName: "vector_tile_count")
        let prefix = try await pipelineLibrary.computePipeline(functionName: "vector_tile_prefix")
        let countWidth = min(count.threadExecutionWidth, count.maxTotalThreadsPerThreadgroup)
        let prefixWidth = min(prefix.threadExecutionWidth, prefix.maxTotalThreadsPerThreadgroup)
        let tileGroups = MTLSize(width: Int(tileCount), height: 1, depth: 1)
        let ticket = try await frameRing.submit(label: "VectorTileCount") { graph throws(RenderingError) in
            let table = try VectorGeometry.bindBuffers(baseBuffers, into: &graph)
            let usages =
                [geometry.uniforms, geometry.primitives].map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } + [
                    PassResourceUsage(resource: tileBinBuffer, access: .readWrite(stages: .dispatch))
                ]
            try graph.computePass(label: "VectorTileCount", usages: usages) { pass in
                pass.setArgumentTable(table)
                pass.setComputePipelineState(count)
                pass.dispatchThreadgroups(tileGroups, threadsPerThreadgroup: MTLSize(width: countWidth, height: 1, depth: 1))
                pass.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)
                pass.setComputePipelineState(prefix)
                pass.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: prefixWidth, height: 1, depth: 1))
            }
        }
        _ = try await ticket.completion()
        let lastBin = unsafe tileBinBuffer.contents().load(fromByteOffset: (Int(tileCount) - 1) * MemoryLayout<VectorTileBin>.stride, as: VectorTileBin.self)
        let indexCount = UInt64(lastBin.offset) + UInt64(lastBin.count)
        let stride = MemoryLayout<UInt32>.stride
        let indexLimit = min(UInt64(UInt32.max) - 1, UInt64(device.maxBufferLength / stride))
        try RenderingError.require(max(1, indexCount) <= indexLimit, .capacity(Int(clamping: indexCount), limit: Int(clamping: indexLimit)))
        let length = max(1, Int(indexCount)) * stride
        let tilePrimitiveBuffer = try VectorGeometry.makeSharedBuffer(device: device, length: length, label: "VectorTilePrimitives")
        switch indexCount {
        case 0: ()
        default:
            let scatter = try await pipelineLibrary.computePipeline(functionName: "vector_tile_scatter")
            let scatterWidth = min(scatter.threadExecutionWidth, scatter.maxTotalThreadsPerThreadgroup)
            let scatterTicket = try await frameRing.submit(label: "VectorTileScatter") { graph throws(RenderingError) in
                let table = try VectorGeometry.bindBuffers(baseBuffers + [tilePrimitiveBuffer], into: &graph)
                let usages =
                    [geometry.uniforms, geometry.primitives, tileBinBuffer].map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } + [
                        PassResourceUsage(resource: tilePrimitiveBuffer, access: .write(stages: .dispatch))
                    ]
                try graph.computePass(label: "VectorTileScatter", usages: usages) { pass in
                    pass.setArgumentTable(table)
                    pass.setComputePipelineState(scatter)
                    pass.dispatchThreadgroups(tileGroups, threadsPerThreadgroup: MTLSize(width: scatterWidth, height: 1, depth: 1))
                }
            }
            _ = try await scatterTicket.completion()
        }
        return VectorSceneBuffers(
            uniformBuffer: geometry.uniforms, primitiveBuffer: geometry.primitives, moleculeBuffer: geometry.molecules, tileBinBuffer: tileBinBuffer, tilePrimitiveBuffer: tilePrimitiveBuffer,
            clipSpanBuffer: geometry.clipSpans, clipBuffer: geometry.clips, tileGridSize: MTLSize(width: Int(tilesX), height: Int(tilesY), depth: 1),
            viewportSize: MTLSize(width: Int(viewportWidth), height: Int(viewportHeight), depth: 1), primitiveCount: primitives.count)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

actor VectorPreparation {
    private static let defaultCacheCapacity = 8

    private let device: any MTLDevice
    private var geometry = BoundedCache<VectorSceneData, VectorGeometryBuffers>(capacity: defaultCacheCapacity)
    private var bins = BoundedCache<VectorSceneData, VectorSceneBuffers>(capacity: defaultCacheCapacity)
    private var pending: [VectorSceneData: Task<Result<VectorSceneBuffers, RenderingError>, Never>] = [:]

    init(device: any MTLDevice) { self.device = device }

    func raster(for scene: VectorSceneData) throws(RenderingError) -> VectorGeometryBuffers {
        switch geometry.touch(scene) {
        case let held?: return held
        case nil:
            let result = try scene.makeGeometryBuffers(device: device)
            geometry.insert(result, forKey: scene)
            return result
        }
    }

    func binned(for scene: VectorSceneData, ring: FrameRing, library: PipelineLibrary) async throws(RenderingError) -> VectorSceneBuffers {
        switch bins.touch(scene) {
        case let result?: return result
        case nil:
            switch pending[scene] {
            case let task?: return try await task.value.get()
            case nil:
                let geometry = try raster(for: scene)
                let task = Task { await Result { () async throws(RenderingError) in try await scene.makeBuffers(frameRing: ring, pipelineLibrary: library, geometry: geometry) } }
                pending[scene] = task
                let outcome = await task.value
                pending[scene] = nil
                let built = try outcome.get()
                bins.insert(built, forKey: scene)
                return built
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum VectorGeometry: Sendable {
    // --- [CONSTANTS]

    public struct Configuration: Equatable, Sendable {
        public var tileSize: UInt32
        public var parallelPathThreshold: Int
        public var outlinerCosThreshold: Float
        public var degenerateDistanceSquared: Float
        public var cubicFlatnessToleranceScaled: Float
        public var maxCubicSubdivisionDepth: Int
        public var maxOutlinerSubdivisionDepth: Int

        public static let standard = Self()

        public init(
            tileSize: UInt32 = 16, parallelPathThreshold: Int = 16, outlinerCosThreshold: Float = 0.70710678, degenerateDistanceSquared: Float = 1e-10, cubicFlatnessToleranceScaled: Float = 13.5,
            maxCubicSubdivisionDepth: Int = 4, maxOutlinerSubdivisionDepth: Int = 3
        ) {
            self.tileSize = max(tileSize, 1)
            self.parallelPathThreshold = max(parallelPathThreshold, 1)
            self.outlinerCosThreshold = outlinerCosThreshold
            self.degenerateDistanceSquared = max(degenerateDistanceSquared, 0)
            self.cubicFlatnessToleranceScaled = max(cubicFlatnessToleranceScaled, 0)
            self.maxCubicSubdivisionDepth = max(maxCubicSubdivisionDepth, 0)
            self.maxOutlinerSubdivisionDepth = max(maxOutlinerSubdivisionDepth, 0)
        }
    }

    public static let defaultTileSize: UInt32 = Configuration.standard.tileSize

    // --- [SCENE_BUILDING]

    private struct PreparedGeometry: Sendable {
        let bounds: SIMD4<Float>
        let molecules: [Point16]
        let quadCount: UInt32
        let digest: UInt64
    }

    private struct PreparedPath: Sendable {
        let geometry: PreparedGeometry
        let fillColor: SIMD4<Float>
        let strokeColor: SIMD4<Float>
        let strokeWidth: Float
        let fillRule: VectorFillRule
        let blendMode: ShaderBlendMode
        let clips: [(geometry: PreparedGeometry?, fillRule: VectorFillRule, opacity: Float)]
    }

    public static func buildScene(
        paths: [VectorPath], viewportWidth: UInt32, viewportHeight: UInt32, tileSize: UInt32 = defaultTileSize, backgroundColor: SIMD4<Float> = .zero, configuration: Configuration = .standard
    ) -> VectorSceneData {
        let effectiveTileSize = tileSize == defaultTileSize ? configuration.tileSize : tileSize
        let prepared =
            paths.count < configuration.parallelPathThreshold ? paths.compactMap { preparePath($0, configuration: configuration) } : preparePathsConcurrently(paths, configuration: configuration)
        let built = prepared.reduce(into: (primitives: [VectorPrimitiveDescriptor](), molecules: [Point16](), cache: [UInt64: [(offset: UInt32, count: UInt32, extent: SIMD2<Float>)]]())) {
            scene, item in
            func intern(_ geometry: PreparedGeometry) -> UInt32 {
                let extent = geometry.bounds.highHalf
                let cached = scene.cache[geometry.digest]?.first { candidate in
                    let start = Int(candidate.offset)
                    return candidate.extent == extent && candidate.count == geometry.quadCount && scene.molecules[start..<(start + geometry.molecules.count)].elementsEqual(geometry.molecules)
                }
                switch cached {
                case let cached?: return cached.offset
                case nil:
                    let offset = UInt32(scene.molecules.count)
                    scene.molecules.append(contentsOf: geometry.molecules)
                    scene.cache[geometry.digest, default: []].append((offset: offset, count: geometry.quadCount, extent: extent))
                    return offset
                }
            }

            let offset = intern(item.geometry)
            let clipDescriptors = item.clips.map { clip in
                VectorClipDescriptor(
                    bounds: clip.geometry?.bounds ?? .zero, moleculeOffset: clip.geometry.map(intern) ?? 0, quadCount: clip.geometry?.quadCount ?? 0, fillRule: clip.fillRule, opacity: clip.opacity)
            }
            scene.primitives.append(
                VectorPrimitiveDescriptor(
                    bounds: item.geometry.bounds, fillColor: item.fillColor, strokeColor: item.strokeColor, moleculeOffset: offset, quadCount: item.geometry.quadCount, strokeWidth: item.strokeWidth,
                    fillRule: item.fillRule, blendMode: item.blendMode, geometryDigest: item.geometry.digest, clips: clipDescriptors))
        }

        return VectorSceneData(
            viewportWidth: max(viewportWidth, 1), viewportHeight: max(viewportHeight, 1), tileSize: max(effectiveTileSize, 1), backgroundColor: backgroundColor, primitives: built.primitives,
            molecules: built.molecules, deduplicatedGeometryCount: built.cache.values.reduce(0) { sum, entries in sum + entries.count })
    }

    private static func preparePathsConcurrently(_ paths: [VectorPath], configuration: Configuration) -> [PreparedPath] {
        let parallelism = ProcessInfo.processInfo.activeProcessorCount
        let batchSize = 1 + (paths.count - 1) / parallelism
        let batches = paths.chunks(ofCount: batchSize)
        let prepared = Mutex<[[PreparedPath]]>(Array(repeating: [], count: batches.count))
        DispatchQueue.concurrentPerform(iterations: batches.count) { index in
            let start = index * batchSize
            let batch = paths[start..<(start + min(batchSize, paths.count - start))].compactMap { preparePath($0, configuration: configuration) }
            prepared.withLock { $0[index] = batch }
        }
        return prepared.withLock { items in items.flatMap(\.self) }
    }

    private static func preparePath(_ path: VectorPath, configuration: Configuration) -> PreparedPath? {
        prepareGeometry(path.segments, configuration: configuration).map { geometry in
            PreparedPath(
                geometry: geometry, fillColor: path.fillColor, strokeColor: path.strokeColor, strokeWidth: path.strokeWidth.isFinite ? max(path.strokeWidth, 0) : 0, fillRule: path.fillRule,
                blendMode: path.blendMode, clips: path.clips.map { clip in (geometry: prepareGeometry(clip.segments, configuration: configuration), fillRule: clip.fillRule, opacity: clip.opacity) })
        }
    }

    private static func prepareGeometry(_ segments: [VectorSegment], configuration: Configuration) -> PreparedGeometry? {
        let quadratics = flattenToMonotonicQuadratics(segments, configuration: configuration)
        let bounds = computeBounds(of: quadratics)
        switch UInt32(exactly: quadratics.count) {
        case let count? where count > 0 && isFinite(bounds.lowHalf) && isFinite(bounds.highHalf):
            let origin = bounds.lowHalf
            let extent = bounds.highHalf
            let invExtent = SIMD2<Float>(extent.x > 1e-6 ? 1.0 / extent.x : 0, extent.y > 1e-6 ? 1.0 / extent.y : 0)
            let molecules = quadratics.flatMap { quad in
                [
                    Point16(point: quad.p0, origin: origin, inverseExtent: invExtent, isCurve: false), Point16(point: quad.p1, origin: origin, inverseExtent: invExtent, isCurve: true),
                    Point16(point: quad.p2, origin: origin, inverseExtent: invExtent, isCurve: false)
                ]
            }
            return PreparedGeometry(bounds: bounds, molecules: molecules, quadCount: count, digest: contentDigest(molecules.span, bounds: bounds))
        default: return nil
        }
    }

    // --- [CURVE_OPERATIONS]

    public static func splitQuadraticMonotonic(_ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ p2: SIMD2<Float>) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        let finite = isFinite(p0) && isFinite(p1) && isFinite(p2)
        let incoming = p1 - p0
        let denominator = incoming - (p2 - p1)
        let roots = incoming / denominator
        let x = finite && abs(denominator.x) > 1e-6 && roots.x > 1e-4 && roots.x < 1 - 1e-4 ? roots.x : nil
        let y = finite && abs(denominator.y) > 1e-6 && roots.y > 1e-4 && roots.y < 1 - 1e-4 ? roots.y : nil
        switch (x, y) {
        case (let x?, let y?) where x != y:
            let (first, rest) = splitQuadratic(p0, p1, p2, at: min(x, y))
            let (second, third) = splitQuadratic(rest.p0, rest.p1, rest.p2, at: abs(x - y) / (1 - min(x, y)))
            return [first, second, third]
        case (let t?, _), (nil, let t?):
            let (first, second) = splitQuadratic(p0, p1, p2, at: t)
            return [first, second]
        case (nil, nil): return finite ? [(p0, p1, p2)] : []
        }
    }

    public static func subdivideOutliner(
        _ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ p2: SIMD2<Float>, configuration: Configuration = .standard
    ) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] { isFinite(p0) && isFinite(p1) && isFinite(p2) ? subdivideOutliner(p0, p1, p2, depth: 0, configuration: configuration) : [] }

    public static func contentDigest(_ molecules: [Point16], bounds: SIMD4<Float>) -> UInt64 { contentDigest(molecules.span, bounds: bounds) }

    public static func contentDigest(_ molecules: Span<Point16>, bounds: SIMD4<Float>) -> UInt64 {
        let prime1: UInt64 = 11_400_714_785_074_694_791
        let prime2: UInt64 = 14_029_467_366_897_019_727
        let prime3: UInt64 = 1_609_587_929_392_839_161
        let prime5: UInt64 = 2_870_177_450_012_600_261

        func mixLane(_ acc: UInt64, _ value: UInt64) -> UInt64 {
            let lane = value &* prime2
            let mixed = acc ^ ((lane << 31) | (lane >> 33)) &* prime1
            return ((mixed << 27) | (mixed >> 37)) &* prime1 &+ prime3
        }

        let packed = molecules.indices.reduce(prime5 &+ UInt64(molecules.count &* 4)) { acc, index in mixLane(acc, UInt64(molecules[index].packed)) }
        let widthBits = bounds.z.isZero ? UInt64.zero : UInt64(bounds.z.bitPattern)
        let heightBits = bounds.w.isZero ? UInt64.zero : UInt64(bounds.w.bitPattern)
        let acc = mixLane(mixLane(packed, widthBits), heightBits)
        let avalanche1 = (acc ^ (acc >> 33)) &* prime2
        let avalanche2 = (avalanche1 ^ (avalanche1 >> 29)) &* prime3
        return avalanche2 ^ (avalanche2 >> 32)
    }

    // --- [PRIVATE]

    private static func subdivideOutliner(
        _ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ p2: SIMD2<Float>, depth: Int, configuration: Configuration
    ) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        let d0 = p1 - p0
        let d1 = p2 - p1
        switch min(simd_length_squared(d0), simd_length_squared(d1)) {
        case ...configuration.degenerateDistanceSquared: return simd_length_squared(p2 - p0) > configuration.degenerateDistanceSquared ? [(p0, p0 * 0.5 + p2 * 0.5, p2)] : []
        default:
            switch simd_dot(simd_normalize(d0), simd_normalize(d1)) {
            case -Float.greatestFiniteMagnitude...configuration.outlinerCosThreshold where depth < configuration.maxOutlinerSubdivisionDepth:
                let (left, right) = splitQuadratic(p0, p1, p2, at: 0.5)
                return subdivideOutliner(left.p0, left.p1, left.p2, depth: depth + 1, configuration: configuration)
                    + subdivideOutliner(right.p0, right.p1, right.p2, depth: depth + 1, configuration: configuration)
            default: return [(p0, p1, p2)]
            }
        }
    }

    private static func splitQuadratic(
        _ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ p2: SIMD2<Float>, at t: Float
    ) -> ((p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>), (p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)) {
        let q0 = simd_mix(p0, p1, SIMD2<Float>(repeating: t))
        let q1 = simd_mix(p1, p2, SIMD2<Float>(repeating: t))
        let mid = simd_mix(q0, q1, SIMD2<Float>(repeating: t))
        return ((p0, q0, mid), (mid, q1, p2))
    }

    private static func flattenToMonotonicQuadratics(_ segments: [VectorSegment], configuration: Configuration) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        segments.flatMap { segment -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] in
            let curves: [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] =
                switch segment {
                case .line(let a, let b): isFinite(a) && isFinite(b) && simd_length_squared(b - a) > configuration.degenerateDistanceSquared ? [(a, a * 0.5 + b * 0.5, b)] : []
                case .quadratic(let p0, let p1, let p2): [(p0, p1, p2)]
                case .cubic(let p0, let p1, let p2, let p3):
                    isFinite(p0) && isFinite(p1) && isFinite(p2) && isFinite(p3) ? approximateCubicAsQuadratics(p0, p1, p2, p3, depth: 0, configuration: configuration) : []
                }
            switch segment {
            case .line: return curves
            case .quadratic, .cubic:
                return curves.lazy.flatMap { quad in splitQuadraticMonotonic(quad.p0, quad.p1, quad.p2) }.flatMap { quad in subdivideOutliner(quad.p0, quad.p1, quad.p2, configuration: configuration) }
            }
        }
    }

    private static func approximateCubicAsQuadratics(
        _ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ p2: SIMD2<Float>, _ p3: SIMD2<Float>, depth: Int, configuration: Configuration
    ) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        let inflectionVector = p3 - 3 * p2 + 3 * p1 - p0
        let tolerance = configuration.cubicFlatnessToleranceScaled
        switch simd_length_squared(inflectionVector) {
        case (tolerance * tolerance).nextUp... where depth < configuration.maxCubicSubdivisionDepth:
            let p01 = p0 * 0.5 + p1 * 0.5
            let p12 = p1 * 0.5 + p2 * 0.5
            let p23 = p2 * 0.5 + p3 * 0.5
            let p012 = p01 * 0.5 + p12 * 0.5
            let p123 = p12 * 0.5 + p23 * 0.5
            let mid = p012 * 0.5 + p123 * 0.5
            return approximateCubicAsQuadratics(p0, p01, p012, mid, depth: depth + 1, configuration: configuration)
                + approximateCubicAsQuadratics(mid, p123, p23, p3, depth: depth + 1, configuration: configuration)
        default:
            let m0 = simd_mix(p0, p1, SIMD2<Float>(repeating: 0.75))
            let m1 = simd_mix(p3, p2, SIMD2<Float>(repeating: 0.75))
            let mid = m0 * 0.5 + m1 * 0.5
            return [(p0, m0, mid), (mid, m1, p3)]
        }
    }

    private static func computeBounds(of quadratics: [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)]) -> SIMD4<Float> {
        let initial = (min: SIMD2<Float>(repeating: .greatestFiniteMagnitude), max: SIMD2<Float>(repeating: -.greatestFiniteMagnitude))
        let extrema = quadratics.reduce(initial) { current, quad in
            (min: simd_min(current.min, simd_min(quad.p0, simd_min(quad.p1, quad.p2))), max: simd_max(current.max, simd_max(quad.p0, simd_max(quad.p1, quad.p2))))
        }
        let extent = simd_max(extrema.max - extrema.min, .zero)
        return SIMD4<Float>(extrema.min.x, extrema.min.y, extent.x, extent.y)
    }

    private static func isFinite(_ point: SIMD2<Float>) -> Bool { point.x.isFinite && point.y.isFinite }

    fileprivate static func bindBuffers(_ buffers: [any MTLBuffer], into graph: inout PassGraph, output: (any MTLTexture)? = nil) throws(RenderingError) -> any MTL4ArgumentTable {
        try graph.argumentTable(buffers: buffers.map { .buffer($0) }, textures: [output])
    }

    static func makeSharedBuffer(device: any MTLDevice, length: Int, label: String) throws(RenderingError) -> any MTLBuffer {
        switch device.makeBuffer(length: length, options: .storageModeShared) {
        case let buffer?:
            buffer.label = label
            return buffer
        case nil: throw .init(.unavailable(.buffer(bytes: length)))
        }
    }

    static func makeSharedBuffer<T: BitwiseCopyable>(device: any MTLDevice, value: T, label: String) throws(RenderingError) -> any MTLBuffer {
        let buffer = try makeSharedBuffer(device: device, length: MemoryLayout<T>.stride, label: label)
        withUnsafeBytes(of: value) { source in unsafe copySharedBytes(source, into: buffer) }
        return buffer
    }

    static func makeSharedBuffer<T: BitwiseCopyable>(device: any MTLDevice, array: [T], label: String) throws(RenderingError) -> any MTLBuffer {
        switch array.count {
        case 0: return try makeSharedBuffer(device: device, length: MemoryLayout<T>.stride, label: label)
        default:
            return try array.span.withUnsafeBytes { source throws(RenderingError) in
                switch source.count {
                case let length where length <= device.maxBufferLength:
                    switch unsafe source.baseAddress.flatMap({ unsafe device.makeBuffer(bytes: $0, length: length, options: .storageModeShared) }) {
                    case let buffer?:
                        buffer.label = label
                        return buffer
                    case nil: throw .init(.unavailable(.buffer(bytes: length)))
                    }
                case let length: throw .init(.unmet(.capacity(length, limit: device.maxBufferLength)))
                }
            }
        }
    }
}
