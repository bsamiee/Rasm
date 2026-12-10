@unsafe @preconcurrency public import Metal
internal import ShaderABI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum VectorFillRule: UInt32, Sendable {
    case nonZero = 0
    case evenOdd = 1

    var abiRule: rasm_vector_fill_rule {
        switch self {
            case .nonZero: rasm_vector_fill_rule_non_zero
            case .evenOdd: rasm_vector_fill_rule_even_odd
        }
    }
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

public struct VectorPath: Equatable, Sendable {
    public let segments: [VectorSegment]
    public let fillColor: SIMD4<Float>
    public let strokeColor: SIMD4<Float>
    public let strokeWidth: Float
    public let fillRule: VectorFillRule

    public init(
        segments: [VectorSegment],
        fillColor: SIMD4<Float>,
        strokeColor: SIMD4<Float> = .zero,
        strokeWidth: Float = 0,
        fillRule: VectorFillRule = .nonZero,
    ) {
        self.segments = segments
        self.fillColor = fillColor
        self.strokeColor = strokeColor
        self.strokeWidth = strokeWidth
        self.fillRule = fillRule
    }
}

public struct VectorPrimitiveDescriptor: Equatable, Sendable {
    public let bounds: SIMD4<Float>
    public let fillColor: SIMD4<Float>
    public let strokeColor: SIMD4<Float>
    public let pointOffset: UInt32
    public let pointCount: UInt32
    public let strokeWidth: Float
    public let fillRule: VectorFillRule
    public let geometryDigest: UInt64
}

public struct VectorSceneBuffers: Sendable {
    public let uniformBuffer: any MTLBuffer
    public let primitiveBuffer: any MTLBuffer
    public let pointBuffer: any MTLBuffer
    public let tileBinBuffer: any MTLBuffer
    public let tilePrimitiveBuffer: any MTLBuffer
    public let tileGridSize: MTLSize
    public let primitiveCount: Int
}

public struct VectorSceneData: Equatable, Sendable {
    public let viewportWidth: UInt32
    public let viewportHeight: UInt32
    public let tileSize: UInt32
    public let backgroundColor: SIMD4<Float>
    public let primitives: [VectorPrimitiveDescriptor]
    public let points: [SIMD2<Float>]
    public let molecules: [Point16]
    public let tileCapacityPerBin: UInt32
    public let deduplicatedGeometryCount: Int

    public var tilesX: UInt32 {
        (viewportWidth + max(tileSize, 1) - 1) / max(tileSize, 1)
    }

    public var tilesY: UInt32 {
        (viewportHeight + max(tileSize, 1) - 1) / max(tileSize, 1)
    }

    public func makeBuffers(device: any MTLDevice) throws(MetalPipelineError) -> VectorSceneBuffers {
        let uniforms = rasm_vector_tile_uniforms(
            background_color: backgroundColor,
            viewport_width: viewportWidth,
            viewport_height: viewportHeight,
            tile_size: max(tileSize, 1),
            primitive_count: UInt32(primitives.count),
        )
        let abiPrimitives: [rasm_vector_primitive] = primitives.map { descriptor in
            rasm_vector_primitive(
                bounds: descriptor.bounds,
                fill_color: descriptor.fillColor,
                stroke_color: descriptor.strokeColor,
                point_offset: descriptor.pointOffset,
                point_count: descriptor.pointCount,
                stroke_width: descriptor.strokeWidth,
                fill_rule: descriptor.fillRule.abiRule,
            )
        }
        let binCount = Int(tilesX * tilesY)
        let perBinCapacity = max(tileCapacityPerBin, 1)
        let bins: [rasm_vector_tile_bin] = (0..<binCount).map { index in
            rasm_vector_tile_bin(offset: UInt32(index) * perBinCapacity, count: perBinCapacity)
        }
        let uniformBuffer = try VectorGeometry.makeSharedBuffer(device: device, value: uniforms, label: "VectorUniforms")
        let primitiveBuffer = try VectorGeometry.makeSharedBuffer(device: device, array: abiPrimitives, label: "VectorPrimitives")
        let pointBuffer = try VectorGeometry.makeSharedBuffer(device: device, array: points, label: "VectorPoints")
        let tileBinBuffer = try VectorGeometry.makeSharedBuffer(device: device, array: bins, label: "VectorTileBins")
        let tilePrimitiveBytes = max(binCount * Int(perBinCapacity) * MemoryLayout<UInt32>.stride, MemoryLayout<UInt32>.stride)
        guard let tilePrimitiveBuffer = device.makeBuffer(length: tilePrimitiveBytes, options: .storageModeShared) else {
            throw MetalPipelineError(subject: "VectorTilePrimitives", reason: .resourceCreationFailed("MTLBuffer (\(tilePrimitiveBytes) bytes)"))
        }
        return VectorSceneBuffers(
            uniformBuffer: uniformBuffer,
            primitiveBuffer: primitiveBuffer,
            pointBuffer: pointBuffer,
            tileBinBuffer: tileBinBuffer,
            tilePrimitiveBuffer: tilePrimitiveBuffer,
            tileGridSize: MTLSize(width: Int(tilesX), height: Int(tilesY), depth: 1),
            primitiveCount: primitives.count,
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum VectorGeometry: Sendable {
    // --- [TYPES]

    private typealias QuadraticSegment = (p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)

    // --- [CONSTANTS]

    public static let defaultTileSize: UInt32 = 16
    private static let outlinerCosThreshold: Float = 0.70710678
    private static let degenerateDistanceSquared: Float = 1e-10
    private static let cubicFlatnessToleranceScaled: Float = 13.5
    private static let maxCubicSubdivisionDepth = 4
    private static let maxOutlinerSubdivisionDepth = 3

    // --- [SCENE_BUILDING]

    public static func buildScene(
        paths: [VectorPath],
        viewportWidth: UInt32,
        viewportHeight: UInt32,
        tileSize: UInt32 = defaultTileSize,
        backgroundColor: SIMD4<Float> = .zero,
    ) -> VectorSceneData {
        var allPoints: [SIMD2<Float>] = []
        var allMolecules: [Point16] = []
        var geometryCache: [UInt64: (offset: UInt32, count: UInt32)] = [:]

        let primitives: [VectorPrimitiveDescriptor] = paths.compactMap { path in
            let quadratics = flattenToMonotonicQuadratics(path.segments)
            guard !quadratics.isEmpty else { return nil }
            let bounds = computeBounds(of: quadratics)
            let origin = SIMD2<Float>(bounds.x, bounds.y)
            let invExtent = SIMD2<Float>(
                bounds.z > 1e-6 ? 1.0 / bounds.z : 0,
                bounds.w > 1e-6 ? 1.0 / bounds.w : 0,
            )
            let localMolecules: [Point16] = quadratics.flatMap { quad in
                [
                    Point16(point: quad.p0, origin: origin, inverseExtent: invExtent, isCurve: false),
                    Point16(point: quad.p1, origin: origin, inverseExtent: invExtent, isCurve: true),
                    Point16(point: quad.p2, origin: origin, inverseExtent: invExtent, isCurve: false),
                ]
            }
            let digest = xxh64(localMolecules.span, bounds: bounds)
            let range = internGeometry(
                quadratics: quadratics,
                molecules: localMolecules,
                digest: digest,
                cache: &geometryCache,
                points: &allPoints,
                allMolecules: &allMolecules,
            )
            return VectorPrimitiveDescriptor(
                bounds: bounds,
                fillColor: path.fillColor,
                strokeColor: path.strokeColor,
                pointOffset: range.offset,
                pointCount: range.count,
                strokeWidth: path.strokeWidth,
                fillRule: path.fillRule,
                geometryDigest: digest,
            )
        }

        return VectorSceneData(
            viewportWidth: max(viewportWidth, 1),
            viewportHeight: max(viewportHeight, 1),
            tileSize: max(tileSize, 1),
            backgroundColor: backgroundColor,
            primitives: primitives,
            points: allPoints,
            molecules: allMolecules,
            tileCapacityPerBin: UInt32(max(primitives.count, 1)),
            deduplicatedGeometryCount: geometryCache.count,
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
        acc = mixLane(acc, UInt64((bounds.x == 0 ? 0 : bounds.x).bitPattern))
        acc = mixLane(acc, UInt64((bounds.y == 0 ? 0 : bounds.y).bitPattern))
        acc = mixLane(acc, UInt64((bounds.z == 0 ? 0 : bounds.z).bitPattern))
        acc = mixLane(acc, UInt64((bounds.w == 0 ? 0 : bounds.w).bitPattern))
        let avalanche1 = (acc ^ (acc >> 33)) &* prime2
        let avalanche2 = (avalanche1 ^ (avalanche1 >> 29)) &* prime3
        return avalanche2 ^ (avalanche2 >> 32)
    }

    // --- [PRIVATE]

    private static func internGeometry(
        quadratics: [QuadraticSegment],
        molecules: [Point16],
        digest: UInt64,
        cache: inout [UInt64: (offset: UInt32, count: UInt32)],
        points: inout [SIMD2<Float>],
        allMolecules: inout [Point16],
    ) -> (offset: UInt32, count: UInt32) {
        if let cached = cache[digest] {
            return cached
        }
        let offset = UInt32(points.count)
        appendQuadraticChain(quadratics, into: &points)
        let count = UInt32(points.count) - offset
        allMolecules.append(contentsOf: molecules)
        let range = (offset, count)
        cache[digest] = range
        return range
    }

    private static func subdivideOutliner(_ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ p2: SIMD2<Float>, depth: Int) -> [QuadraticSegment] {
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
    ) -> (QuadraticSegment, QuadraticSegment) {
        let q0 = simd_mix(p0, p1, SIMD2<Float>(repeating: t))
        let q1 = simd_mix(p1, p2, SIMD2<Float>(repeating: t))
        let mid = simd_mix(q0, q1, SIMD2<Float>(repeating: t))
        return ((p0, q0, mid), (mid, q1, p2))
    }

    private static func flattenToMonotonicQuadratics(_ segments: [VectorSegment]) -> [QuadraticSegment] {
        segments.flatMap { segment -> [QuadraticSegment] in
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

    private static func approximateCubicAsQuadratics(_ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ p2: SIMD2<Float>, _ p3: SIMD2<Float>, depth: Int) -> [QuadraticSegment] {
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

    private static func appendQuadraticChain(_ quadratics: [QuadraticSegment], into points: inout [SIMD2<Float>]) {
        guard let first = quadratics.first else { return }
        points.append(first.p0)
        for quad in quadratics {
            points.append(quad.p1)
            points.append(quad.p2)
        }
    }

    private static func computeBounds(of quadratics: [QuadraticSegment]) -> SIMD4<Float> {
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

    static func makeSharedBuffer<T: BitwiseCopyable>(device: any MTLDevice, value: T, label: String) throws(MetalPipelineError) -> any MTLBuffer {
        let length = MemoryLayout<T>.stride
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw MetalPipelineError(subject: label, reason: .resourceCreationFailed("MTLBuffer (\(length) bytes)"))
        }
        withUnsafeBytes(of: value) { source in
            unsafe copySharedBytes(source, into: buffer)
        }
        return buffer
    }

    static func makeSharedBuffer<T: BitwiseCopyable>(device: any MTLDevice, array: [T], label: String) throws(MetalPipelineError) -> any MTLBuffer {
        let length = max(array.count * MemoryLayout<T>.stride, MemoryLayout<T>.stride)
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw MetalPipelineError(subject: label, reason: .resourceCreationFailed("MTLBuffer (\(length) bytes)"))
        }
        if !array.isEmpty {
            array.span.withUnsafeBytes { source in
                unsafe copySharedBytes(source, into: buffer)
            }
        }
        return buffer
    }
}
