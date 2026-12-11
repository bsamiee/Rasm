internal import Dispatch
@unsafe @preconcurrency public import Metal
internal import ShaderLayout
internal import Synchronization
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum VectorFillRule: UInt16, Sendable {
    case nonZero = 0
    case evenOdd = 1

    var abiRule: rasm_vector_fill_rule {
        switch self {
            case .nonZero: .non_zero
            case .evenOdd: .even_odd
        }
    }
}

public enum ShaderBlendMode: UInt16, CaseIterable, Sendable {
    case normal = 0
    case multiply
    case screen
    case overlay
    case darken
    case lighten
    case colorDodge
    case colorBurn
    case hardLight
    case softLight
    case difference
    case exclusion
    case hue
    case saturation
    case color
    case luminosity
    case add
    case subtract
    case divide
    case linearLight
    case dissolve
    case linearBurn
    case darkerColor
    case lighterColor
    case vividLight
    case pinLight
    case hardMix
}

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

fileprivate struct VectorClipDescriptor: Equatable, Sendable {
    let bounds: SIMD4<Float>
    let moleculeOffset: UInt32
    let quadCount: UInt32
    let fillRule: VectorFillRule
    let opacity: Float

    var abiClip: rasm_vector_clip {
        rasm_vector_clip(
            bounds: bounds,
            molecule_offset: moleculeOffset,
            quad_count: quadCount,
            fill_rule: UInt32(fillRule.rawValue),
            opacity: opacity,
        )
    }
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
        segments: [VectorSegment],
        fillColor: SIMD4<Float>,
        strokeColor: SIMD4<Float> = .zero,
        strokeWidth: Float = 0,
        fillRule: VectorFillRule = .nonZero,
        blendMode: ShaderBlendMode = .normal,
        clips: [VectorClip] = [],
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

public struct VectorPrimitiveDescriptor: Equatable, Sendable {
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

    public func bindResolve(output: any MTLTexture, into graph: inout PassGraph) throws(MetalPipelineError) -> any MTL4ArgumentTable {
        guard output.width == viewportSize.width, output.height == viewportSize.height else {
            throw MetalPipelineError(subject: "VectorSceneBuffers", reason: .invalidPassUsage("Vector resolve requires the scene viewport extent"))
        }
        return try VectorGeometry.bindBuffers(
            [uniformBuffer, primitiveBuffer, moleculeBuffer, tileBinBuffer, tilePrimitiveBuffer, clipSpanBuffer, clipBuffer],
            into: &graph,
            output: output,
        )
    }
}

public struct VectorSceneData: Equatable, Sendable {
    public let viewportWidth: UInt32
    public let viewportHeight: UInt32
    public let tileSize: UInt32
    public let backgroundColor: SIMD4<Float>
    public let primitives: [VectorPrimitiveDescriptor]
    public let molecules: [Point16]
    public let deduplicatedGeometryCount: Int

    public var tilesX: UInt32 {
        (viewportWidth - 1) / tileSize + 1
    }

    public var tilesY: UInt32 {
        (viewportHeight - 1) / tileSize + 1
    }

    public func makeBuffers(frameRing: FrameRing, pipelineLibrary: PipelineLibrary) async throws(MetalPipelineError) -> VectorSceneBuffers {
        let device = frameRing.device
        let tileCount = UInt64(tilesX) * UInt64(tilesY)
        guard tileCount <= UInt64(UInt32.max), tileCount * UInt64(MemoryLayout<rasm_vector_tile_bin>.stride) <= UInt64(device.maxBufferLength),
            let primitiveCount = UInt32(exactly: primitives.count)
        else {
            throw MetalPipelineError(subject: "VectorSceneData", reason: .invalidPassUsage("Vector tile or primitive count exceeds GPU addressable capacity"))
        }
        let uniforms = rasm_vector_tile_uniforms(
            background_color: backgroundColor,
            viewport_width: viewportWidth,
            viewport_height: viewportHeight,
            tile_size: tileSize,
            primitive_count: primitiveCount,
        )
        let abiPrimitives = primitives.map { descriptor in
            rasm_vector_primitive(
                bounds: descriptor.bounds,
                fill_color: descriptor.fillColor,
                stroke_color: descriptor.strokeColor,
                molecule_offset: descriptor.moleculeOffset,
                quad_count: descriptor.quadCount,
                stroke_width: descriptor.strokeWidth,
                fill_rule: descriptor.fillRule.abiRule,
                blend_mode: descriptor.blendMode.rawValue,
            )
        }
        let clipCount = primitives.reduce(UInt64.zero) { total, primitive in total + UInt64(primitive.clips.count) }
        guard clipCount <= UInt64(UInt32.max), clipCount * UInt64(MemoryLayout<rasm_vector_clip>.stride) <= UInt64(device.maxBufferLength) else {
            throw MetalPipelineError(subject: "VectorSceneData", reason: .invalidPassUsage("Vector clip count exceeds GPU addressable capacity"))
        }
        let clipLayout = primitives.reduce(into: (spans: [rasm_vector_clip_span](), clips: [rasm_vector_clip]())) { layout, primitive in
            layout.spans.append(rasm_vector_clip_span(offset: UInt32(layout.clips.count), count: UInt32(primitive.clips.count)))
            layout.clips.append(contentsOf: primitive.clips.map(\.abiClip))
        }

        let uniformBuffer = try VectorGeometry.makeSharedBuffer(device: device, value: uniforms, label: "VectorUniforms")
        let primitiveBuffer = try VectorGeometry.makeSharedBuffer(device: device, array: abiPrimitives, label: "VectorPrimitives")
        let moleculeBuffer = try VectorGeometry.makeSharedBuffer(device: device, array: molecules, label: "VectorMolecules")
        let tileBinBuffer = try VectorGeometry.makeSharedBuffer(device: device, length: Int(tileCount) * MemoryLayout<rasm_vector_tile_bin>.stride, label: "VectorTileBins")
        let clipSpanBuffer = try VectorGeometry.makeSharedBuffer(device: device, array: clipLayout.spans, label: "VectorClipSpans")
        let clipBuffer = try VectorGeometry.makeSharedBuffer(device: device, array: clipLayout.clips, label: "VectorClips")
        let baseBuffers = [uniformBuffer, primitiveBuffer, moleculeBuffer, tileBinBuffer]

        let count = try await pipelineLibrary.computePipeline(functionName: "vector_tile_count")
        let prefix = try await pipelineLibrary.computePipeline(functionName: "vector_tile_prefix")
        let scatter = try await pipelineLibrary.computePipeline(functionName: "vector_tile_scatter")
        let countWidth = min(count.threadExecutionWidth, count.maxTotalThreadsPerThreadgroup)
        let prefixWidth = min(prefix.threadExecutionWidth, prefix.maxTotalThreadsPerThreadgroup)
        let scatterWidth = min(scatter.threadExecutionWidth, scatter.maxTotalThreadsPerThreadgroup)
        let tileGroups = MTLSize(width: Int(tileCount), height: 1, depth: 1)
        let slot = try await frameRing.acquireSlot()
        let ticket = try frameRing.submit(slot, label: "VectorTileCount") { graph throws(MetalPipelineError) in
            let table = try VectorGeometry.bindBuffers(baseBuffers, into: &graph)
            try graph.computePass(label: "VectorTileCount") { pass in
                pass.setArgumentTable(table)
                pass.setComputePipelineState(count)
                pass.dispatchThreadgroups(tileGroups, threadsPerThreadgroup: MTLSize(width: countWidth, height: 1, depth: 1))
                pass.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)
                pass.setComputePipelineState(prefix)
                pass.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: prefixWidth, height: 1, depth: 1))
            }
        }
        let metrics = try await frameRing.awaitCompletion(ticket)
        if let error = metrics.error {
            throw MetalPipelineError(subject: "VectorTileCount", reason: .submissionFailed(ticket.rawValue, error))
        }
        let lastBin = unsafe tileBinBuffer.contents().load(
            fromByteOffset: (Int(tileCount) - 1) * MemoryLayout<rasm_vector_tile_bin>.stride,
            as: rasm_vector_tile_bin.self,
        )
        let indexCount = UInt64(lastBin.offset) + UInt64(lastBin.count)
        guard indexCount < UInt64(UInt32.max), indexCount * UInt64(MemoryLayout<UInt32>.stride) <= UInt64(device.maxBufferLength) else {
            throw MetalPipelineError(subject: "VectorSceneData", reason: .invalidPassUsage("Compact vector index count exceeds GPU addressable capacity"))
        }
        let tilePrimitiveBuffer = try VectorGeometry.makeSharedBuffer(
            device: device,
            length: max(1, Int(indexCount)) * MemoryLayout<UInt32>.stride,
            label: "VectorTilePrimitives",
        )
        if indexCount > 0 {
            let scatterSlot = try await frameRing.acquireSlot()
            let scatterTicket = try frameRing.submit(scatterSlot, label: "VectorTileScatter") { graph throws(MetalPipelineError) in
                let table = try VectorGeometry.bindBuffers(baseBuffers + [tilePrimitiveBuffer], into: &graph)
                try graph.computePass(label: "VectorTileScatter") { pass in
                    pass.setArgumentTable(table)
                    pass.setComputePipelineState(scatter)
                    pass.dispatchThreadgroups(tileGroups, threadsPerThreadgroup: MTLSize(width: scatterWidth, height: 1, depth: 1))
                }
            }
            let scatterMetrics = try await frameRing.awaitCompletion(scatterTicket)
            if let error = scatterMetrics.error {
                throw MetalPipelineError(subject: "VectorTileScatter", reason: .submissionFailed(scatterTicket.rawValue, error))
            }
        }
        return VectorSceneBuffers(
            uniformBuffer: uniformBuffer,
            primitiveBuffer: primitiveBuffer,
            moleculeBuffer: moleculeBuffer,
            tileBinBuffer: tileBinBuffer,
            tilePrimitiveBuffer: tilePrimitiveBuffer,
            clipSpanBuffer: clipSpanBuffer,
            clipBuffer: clipBuffer,
            tileGridSize: MTLSize(width: Int(tilesX), height: Int(tilesY), depth: 1),
            viewportSize: MTLSize(width: Int(viewportWidth), height: Int(viewportHeight), depth: 1),
            primitiveCount: primitives.count,
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum VectorGeometry: Sendable {
    // --- [CONSTANTS]

    public static let defaultTileSize: UInt32 = 16
    private static let parallelPathThreshold = 16
    private static let outlinerCosThreshold: Float = 0.70710678
    private static let degenerateDistanceSquared: Float = 1e-10
    private static let cubicFlatnessToleranceScaled: Float = 13.5
    private static let maxCubicSubdivisionDepth = 4
    private static let maxOutlinerSubdivisionDepth = 3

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
        paths: [VectorPath],
        viewportWidth: UInt32,
        viewportHeight: UInt32,
        tileSize: UInt32 = defaultTileSize,
        backgroundColor: SIMD4<Float> = .zero,
    ) -> VectorSceneData {
        let prepared: [PreparedPath] =
            switch paths.count >= parallelPathThreshold {
                case false:
                    paths.compactMap(preparePath)
                case true:
                    preparePathsConcurrently(paths)
            }
        let built = prepared.reduce(
            into: (
                primitives: [VectorPrimitiveDescriptor](),
                molecules: [Point16](),
                cache: [UInt64: [(offset: UInt32, count: UInt32, extent: SIMD2<Float>)]](),
            )
        ) { scene, item in
            func intern(_ geometry: PreparedGeometry) -> UInt32 {
                let extent = geometry.bounds.highHalf
                let cached = scene.cache[geometry.digest]?.first { candidate in
                    let start = Int(candidate.offset)
                    return candidate.extent == extent && candidate.count == geometry.quadCount
                        && scene.molecules[start..<(start + geometry.molecules.count)].elementsEqual(geometry.molecules)
                }
                if let cached { return cached.offset }
                let offset = UInt32(scene.molecules.count)
                scene.molecules.append(contentsOf: geometry.molecules)
                scene.cache[geometry.digest, default: []].append((offset: offset, count: geometry.quadCount, extent: extent))
                return offset
            }

            let offset = intern(item.geometry)
            let clipDescriptors = item.clips.map { clip in
                VectorClipDescriptor(
                    bounds: clip.geometry?.bounds ?? .zero,
                    moleculeOffset: clip.geometry.map(intern) ?? 0,
                    quadCount: clip.geometry?.quadCount ?? 0,
                    fillRule: clip.fillRule,
                    opacity: clip.opacity,
                )
            }
            scene.primitives.append(
                VectorPrimitiveDescriptor(
                    bounds: item.geometry.bounds,
                    fillColor: item.fillColor,
                    strokeColor: item.strokeColor,
                    moleculeOffset: offset,
                    quadCount: item.geometry.quadCount,
                    strokeWidth: item.strokeWidth,
                    fillRule: item.fillRule,
                    blendMode: item.blendMode,
                    geometryDigest: item.geometry.digest,
                    clips: clipDescriptors,
                )
            )
        }

        return VectorSceneData(
            viewportWidth: max(viewportWidth, 1),
            viewportHeight: max(viewportHeight, 1),
            tileSize: max(tileSize, 1),
            backgroundColor: backgroundColor,
            primitives: built.primitives,
            molecules: built.molecules,
            deduplicatedGeometryCount: built.cache.values.reduce(0) { sum, entries in sum + entries.count },
        )
    }

    private static func preparePathsConcurrently(_ paths: [VectorPath]) -> [PreparedPath] {
        let prepared = Mutex<[PreparedPath?]>(Array(repeating: nil, count: paths.count))
        DispatchQueue.concurrentPerform(iterations: paths.count) { index in
            let path = preparePath(paths[index])
            prepared.withLock { $0[index] = path }
        }
        return prepared.withLock { items in items.compactMap(\.self) }
    }

    private static func preparePath(_ path: VectorPath) -> PreparedPath? {
        prepareGeometry(path.segments).map { geometry in
            PreparedPath(
                geometry: geometry,
                fillColor: path.fillColor,
                strokeColor: path.strokeColor,
                strokeWidth: path.strokeWidth.isFinite ? max(path.strokeWidth, 0) : 0,
                fillRule: path.fillRule,
                blendMode: path.blendMode,
                clips: path.clips.map { clip in (geometry: prepareGeometry(clip.segments), fillRule: clip.fillRule, opacity: clip.opacity) },
            )
        }
    }

    private static func prepareGeometry(_ segments: [VectorSegment]) -> PreparedGeometry? {
        let quadratics = flattenToMonotonicQuadratics(segments)
        guard !quadratics.isEmpty else { return nil }
        let bounds = computeBounds(of: quadratics)
        let origin = bounds.lowHalf
        let extent = bounds.highHalf
        guard isFinite(origin), isFinite(extent) else { return nil }
        let invExtent = SIMD2<Float>(
            extent.x > 1e-6 ? 1.0 / extent.x : 0,
            extent.y > 1e-6 ? 1.0 / extent.y : 0,
        )
        let localMolecules = quadratics.flatMap { quad in
            [
                Point16(point: quad.p0, origin: origin, inverseExtent: invExtent, isCurve: false),
                Point16(point: quad.p1, origin: origin, inverseExtent: invExtent, isCurve: true),
                Point16(point: quad.p2, origin: origin, inverseExtent: invExtent, isCurve: false),
            ]
        }
        return PreparedGeometry(
            bounds: bounds,
            molecules: localMolecules,
            quadCount: UInt32(quadratics.count),
            digest: xxh64(localMolecules.span, bounds: bounds),
        )
    }

    // --- [CURVE_OPERATIONS]

    public static func splitQuadraticMonotonic(_ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ p2: SIMD2<Float>) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        guard isFinite(p0), isFinite(p1), isFinite(p2) else { return [] }
        let denom = p0 - 2 * p1 + p2
        let candidates: [Float?] = [
            abs(denom.x) > 1e-6 ? (p0.x - p1.x) / denom.x : nil,
            abs(denom.y) > 1e-6 ? (p0.y - p1.y) / denom.y : nil,
        ]
        let splitParams: [Float] = candidates.compactMap { value in
            value.flatMap { t in t > 1e-4 && t < 1 - 1e-4 ? t : nil }
        }.sorted()

        switch splitParams.count {
            case 1:
                let (first, second) = splitQuadratic(p0, p1, p2, at: splitParams[0])
                return [first, second]
            case 2:
                let t0 = splitParams[0]
                let (first, rest) = splitQuadratic(p0, p1, p2, at: t0)
                let localT = (splitParams[1] - t0) / max(1 - t0, 1e-6)
                let (second, third) = splitQuadratic(rest.p0, rest.p1, rest.p2, at: localT)
                return [first, second, third]
            default:
                return [(p0, p1, p2)]
        }
    }

    public static func subdivideOutliner(_ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ p2: SIMD2<Float>) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        subdivideOutliner(p0, p1, p2, depth: 0)
    }

    public static func xxh64(_ molecules: [Point16], bounds: SIMD4<Float>) -> UInt64 {
        xxh64(molecules.span, bounds: bounds)
    }

    public static func xxh64(_ molecules: Span<Point16>, bounds: SIMD4<Float>) -> UInt64 {
        let prime1: UInt64 = 11_400_714_785_074_694_791
        let prime2: UInt64 = 14_029_467_366_897_019_727
        let prime3: UInt64 = 1_609_587_929_392_839_161
        let prime5: UInt64 = 2_870_177_450_012_600_261

        func mixLane(_ acc: UInt64, _ value: UInt64) -> UInt64 {
            let lane = value &* prime2
            let mixed = acc ^ ((lane << 31) | (lane >> 33)) &* prime1
            return ((mixed << 27) | (mixed >> 37)) &* prime1 &+ prime3
        }

        var acc = prime5 &+ UInt64(molecules.count &* 4)
        for index in molecules.indices {
            acc = mixLane(acc, UInt64(molecules[index].packed))
        }
        acc = mixLane(acc, UInt64((bounds.z == 0 ? 0 : bounds.z).bitPattern))
        acc = mixLane(acc, UInt64((bounds.w == 0 ? 0 : bounds.w).bitPattern))
        let avalanche1 = (acc ^ (acc >> 33)) &* prime2
        let avalanche2 = (avalanche1 ^ (avalanche1 >> 29)) &* prime3
        return avalanche2 ^ (avalanche2 >> 32)
    }

    // --- [PRIVATE]

    private static func subdivideOutliner(_ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ p2: SIMD2<Float>, depth: Int) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        guard isFinite(p0), isFinite(p1), isFinite(p2) else { return [] }
        let d0 = p1 - p0
        let d1 = p2 - p1
        guard simd_length_squared(d0) > degenerateDistanceSquared, simd_length_squared(d1) > degenerateDistanceSquared else {
            return simd_length_squared(p2 - p0) > degenerateDistanceSquared ? [(p0, (p0 + p2) * 0.5, p2)] : []
        }
        let dot = simd_dot(simd_normalize(d0), simd_normalize(d1))
        guard depth < maxOutlinerSubdivisionDepth, dot.isFinite, dot <= outlinerCosThreshold else {
            return [(p0, p1, p2)]
        }
        let (left, right) = splitQuadratic(p0, p1, p2, at: 0.5)
        return subdivideOutliner(left.p0, left.p1, left.p2, depth: depth + 1) + subdivideOutliner(right.p0, right.p1, right.p2, depth: depth + 1)
    }

    private static func splitQuadratic(
        _ p0: SIMD2<Float>,
        _ p1: SIMD2<Float>,
        _ p2: SIMD2<Float>,
        at t: Float,
    ) -> ((p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>), (p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)) {
        let q0 = simd_mix(p0, p1, SIMD2<Float>(repeating: t))
        let q1 = simd_mix(p1, p2, SIMD2<Float>(repeating: t))
        let mid = simd_mix(q0, q1, SIMD2<Float>(repeating: t))
        return ((p0, q0, mid), (mid, q1, p2))
    }

    private static func flattenToMonotonicQuadratics(_ segments: [VectorSegment]) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        segments.flatMap { segment -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] in
            switch segment {
                case .line(let a, let b):
                    guard isFinite(a), isFinite(b), simd_length_squared(b - a) > degenerateDistanceSquared else { return [] }
                    return [(a, (a + b) * 0.5, b)]
                case .quadratic(let p0, let p1, let p2):
                    return splitQuadraticMonotonic(p0, p1, p2).flatMap { piece in subdivideOutliner(piece.p0, piece.p1, piece.p2) }
                case .cubic(let p0, let p1, let p2, let p3):
                    guard isFinite(p0), isFinite(p1), isFinite(p2), isFinite(p3) else { return [] }
                    return approximateCubicAsQuadratics(p0, p1, p2, p3, depth: 0).flatMap { quad in
                        splitQuadraticMonotonic(quad.p0, quad.p1, quad.p2).flatMap { piece in subdivideOutliner(piece.p0, piece.p1, piece.p2) }
                    }
            }
        }
    }

    private static func approximateCubicAsQuadratics(
        _ p0: SIMD2<Float>,
        _ p1: SIMD2<Float>,
        _ p2: SIMD2<Float>,
        _ p3: SIMD2<Float>,
        depth: Int,
    ) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
        let inflectionVector = p3 - 3 * p2 + 3 * p1 - p0
        if depth < maxCubicSubdivisionDepth, simd_length(inflectionVector) > cubicFlatnessToleranceScaled {
            let p01 = (p0 + p1) * 0.5
            let p12 = (p1 + p2) * 0.5
            let p23 = (p2 + p3) * 0.5
            let p012 = (p01 + p12) * 0.5
            let p123 = (p12 + p23) * 0.5
            let mid = (p012 + p123) * 0.5
            return approximateCubicAsQuadratics(p0, p01, p012, mid, depth: depth + 1)
                + approximateCubicAsQuadratics(mid, p123, p23, p3, depth: depth + 1)
        }
        let m0 = simd_mix(p0, p1, SIMD2<Float>(repeating: 0.75))
        let m1 = simd_mix(p3, p2, SIMD2<Float>(repeating: 0.75))
        let mid = (m0 + m1) * 0.5
        return [(p0, m0, mid), (mid, m1, p3)]
    }

    private static func computeBounds(of quadratics: [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)]) -> SIMD4<Float> {
        let initial = (
            min: SIMD2<Float>(repeating: .greatestFiniteMagnitude),
            max: SIMD2<Float>(repeating: -.greatestFiniteMagnitude),
        )
        let extrema = quadratics.reduce(initial) { current, quad in
            (
                min: simd_min(current.min, simd_min(quad.p0, simd_min(quad.p1, quad.p2))),
                max: simd_max(current.max, simd_max(quad.p0, simd_max(quad.p1, quad.p2))),
            )
        }
        let extent = simd_max(extrema.max - extrema.min, .zero)
        return SIMD4<Float>(extrema.min.x, extrema.min.y, extent.x, extent.y)
    }

    private static func isFinite(_ point: SIMD2<Float>) -> Bool {
        point.x.isFinite && point.y.isFinite
    }

    fileprivate static func bindBuffers(
        _ buffers: [any MTLBuffer],
        into graph: inout PassGraph,
        output: (any MTLTexture)? = nil,
    ) throws(MetalPipelineError) -> any MTL4ArgumentTable {
        let table = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: buffers.count, textures: output == nil ? 0 : 1))
        let writer = ArgumentTableWriter(table: table)
        for (index, buffer) in buffers.enumerated() {
            writer.setBuffer(buffer, at: index, residency: &graph.residency)
        }
        if let output {
            writer.setTexture(output, at: 0, residency: &graph.residency)
        }
        graph.residency.retain(table: table)
        return table
    }

    static func makeSharedBuffer(device: any MTLDevice, length: Int, label: String) throws(MetalPipelineError) -> any MTLBuffer {
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw MetalPipelineError(subject: label, reason: .resourceCreationFailed("MTLBuffer (\(length) bytes)"))
        }
        buffer.label = label
        return buffer
    }

    static func makeSharedBuffer<T: BitwiseCopyable>(device: any MTLDevice, value: T, label: String) throws(MetalPipelineError) -> any MTLBuffer {
        let buffer = try makeSharedBuffer(device: device, length: MemoryLayout<T>.stride, label: label)
        withUnsafeBytes(of: value) { source in
            unsafe copySharedBytes(source, into: buffer)
        }
        return buffer
    }

    static func makeSharedBuffer<T: BitwiseCopyable>(device: any MTLDevice, array: [T], label: String) throws(MetalPipelineError) -> any MTLBuffer {
        let length = max(array.count * MemoryLayout<T>.stride, MemoryLayout<T>.stride)
        let buffer = try makeSharedBuffer(device: device, length: length, label: label)
        if !array.isEmpty {
            array.span.withUnsafeBytes { source in
                unsafe copySharedBytes(source, into: buffer)
            }
        }
        return buffer
    }
}
