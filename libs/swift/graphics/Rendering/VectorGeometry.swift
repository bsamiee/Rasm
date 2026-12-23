internal import Algorithms
internal import Dispatch
internal import Foundation
internal import ShadingLayout
internal import Synchronization
internal import VectorLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct Point16: Hashable, BitwiseCopyable, Sendable {
    private static let coordinateMask = UInt32(Int16.max)
    private static let curveMask = coordinateMask + 1

    public let packed: UInt32

    public init(x: UInt16, y: UInt16, isCurve: Bool) {
        let clampedX = min(UInt32(x), Self.coordinateMask)
        let clampedY = min(UInt32(y), Self.coordinateMask)
        self.packed = clampedX | (isCurve ? Self.curveMask : 0) | (clampedY << UInt16.bitWidth)
    }

    public init(point: SIMD2<Float>, origin: SIMD2<Float>, inverseExtent: SIMD2<Float>, isCurve: Bool) {
        let normalized = simd_clamp((point - origin) * inverseExtent, .zero, .one)
        let quantized = SIMD2<UInt16>(normalized * Float(Self.coordinateMask), rounding: .toNearestOrAwayFromZero)
        self.init(x: quantized.x, y: quantized.y, isCurve: isCurve)
    }

    public var x: UInt16 { UInt16(packed & Self.coordinateMask) }
    public var y: UInt16 { UInt16((packed >> UInt16.bitWidth) & Self.coordinateMask) }
    public var isCurve: Bool { (packed & Self.curveMask) != 0 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum VectorGeometry: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var tileSize: UInt32
        public var parallelPathThreshold: Int
        public var outlinerCosThreshold: Float
        public var degenerateDistanceSquared: Float
        public var cubicTolerance: Float
        public var maxCubicSubdivisionDepth: Int
        public var maxOutlinerSubdivisionDepth: Int

        public static let standard = Self()

        public init(
            tileSize: UInt32 = 16, parallelPathThreshold: Int = 16, outlinerCosThreshold: Float = Float(0.5).squareRoot(), degenerateDistanceSquared: Float = 1e-10, cubicTolerance: Float = 0.25,
            maxCubicSubdivisionDepth: Int = 5, maxOutlinerSubdivisionDepth: Int = 3
        ) {
            self.tileSize = max(tileSize, 1)
            self.parallelPathThreshold = max(parallelPathThreshold, 1)
            self.outlinerCosThreshold = outlinerCosThreshold
            self.degenerateDistanceSquared = max(degenerateDistanceSquared, 0)
            self.cubicTolerance = max(cubicTolerance, 0)
            self.maxCubicSubdivisionDepth = max(maxCubicSubdivisionDepth, 0)
            self.maxOutlinerSubdivisionDepth = max(maxOutlinerSubdivisionDepth, 0)
        }
    }

    private struct Shape: Hashable, Sendable {
        let extent: SIMD2<Float>
        let points: [Point16]
    }

    private struct PreparedGeometry: Sendable {
        let origin: SIMD2<Float>
        let shape: Shape
        var bounds: SIMD4<Float> { SIMD4(lowHalf: origin, highHalf: shape.extent) }
        var quadCount: UInt32 { UInt32(shape.points.count / 3) }
    }

    private struct PreparedPath: Sendable {
        let index: Int
        let path: VectorPath
        let geometry: PreparedGeometry
        let clips: [PreparedGeometry?]
    }

    // --- [SCENES]

    public static func buildScene(
        paths: [VectorPath], viewportWidth: UInt32, viewportHeight: UInt32, backgroundColor: SIMD4<Float> = .zero, coverage: VectorCoverage = .init(), configuration: Configuration = .standard
    ) -> VectorScene {
        let viewport = SIMD2(max(viewportWidth, 1), max(viewportHeight, 1))
        let prepared =
            paths.count < max(configuration.parallelPathThreshold, 1) ? preparePaths(paths[...], configuration: configuration) : preparePathsConcurrently(paths, configuration: configuration)
        let built = prepared.reduce(into: (primitives: [VectorPrimitive](), points: [Point16](), spans: [VectorClipSpan](), clips: [VectorClipRecord](), offsets: [Shape: UInt32]())) { scene, item in
            func intern(_ geometry: PreparedGeometry) -> UInt32 {
                switch scene.offsets[geometry.shape] {
                case let offset?: return offset
                case nil:
                    let offset = UInt32(scene.points.count)
                    scene.points.append(contentsOf: geometry.shape.points)
                    scene.offsets[geometry.shape] = offset
                    return offset
                }
            }
            let path = item.path
            let width = path.strokeWidthUnit.pixelLength(of: path.strokeWidth, in: viewport)
            let offset = intern(item.geometry)
            scene.primitives.append(
                VectorPrimitive(
                    bounds: item.geometry.bounds, fillColor: path.fillColor, strokeColor: path.strokeColor, pointOffset: offset, quadCount: item.geometry.quadCount,
                    strokeWidth: width.isFinite ? max(width, 0) : 0, fillRule: path.fillRule, blendMode: UInt16(path.blendMode.rawValue), fillImage: .init(), strokeImage: .init()))
            scene.spans.append(VectorClipSpan(offset: UInt32(scene.clips.count), count: UInt32(item.clips.count)))
            let clips = zip(path.clips, item.clips).map { clip, geometry in
                VectorClipRecord(bounds: geometry?.bounds ?? .zero, pointOffset: geometry.map(intern) ?? 0, quadCount: geometry?.quadCount ?? 0, opacity: clip.opacity, fillRule: clip.fillRule)
            }
            scene.clips.append(contentsOf: clips)
        }
        let uniforms = VectorTileUniforms(
            backgroundColor: backgroundColor, viewportWidth: viewport.x, viewportHeight: viewport.y, tileSize: max(configuration.tileSize, 1), primitiveCount: UInt32(built.primitives.count))
        return VectorScene(
            uniforms: uniforms, primitives: built.primitives, pathIndices: prepared.map(\.index), points: built.points, spans: built.spans, clips: built.clips, uniqueCount: built.offsets.count,
            coverage: coverage)
    }

    private static func preparePathsConcurrently(_ paths: [VectorPath], configuration: Configuration) -> [PreparedPath] {
        let batches = Array(paths.chunks(ofCount: 1 + (paths.count - 1) / ProcessInfo.processInfo.activeProcessorCount))
        let prepared = Mutex<[[PreparedPath]]>(Array(repeating: [], count: batches.count))
        DispatchQueue.concurrentPerform(iterations: batches.count) { index in
            let batch = preparePaths(batches[index], configuration: configuration)
            prepared.withLock { $0[index] = batch }
        }
        return prepared.withLock { items in items.flatMap(\.self) }
    }

    private static func preparePaths(_ paths: ArraySlice<VectorPath>, configuration: Configuration) -> [PreparedPath] {
        paths.indexed().compactMap { index, path in
            prepareGeometry(path.segments, configuration: configuration).map { geometry in
                PreparedPath(index: index, path: path, geometry: geometry, clips: path.clips.map { prepareGeometry($0.segments, configuration: configuration) })
            }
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
            let points = quadratics.flatMap { quad in
                [
                    Point16(point: quad.p0, origin: origin, inverseExtent: invExtent, isCurve: false), Point16(point: quad.p1, origin: origin, inverseExtent: invExtent, isCurve: true),
                    Point16(point: quad.p2, origin: origin, inverseExtent: invExtent, isCurve: false)
                ]
            }
            return PreparedGeometry(origin: origin, shape: Shape(extent: extent, points: points))
        default: return nil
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

    // --- [CURVES]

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
        func outline(_ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ p2: SIMD2<Float>) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] {
            splitQuadraticMonotonic(p0, p1, p2).flatMap { subdivideOutliner($0.p0, $0.p1, $0.p2, configuration: configuration) }
        }
        return segments.flatMap { segment -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)] in
            switch segment {
            case .line(let a, let b): isFinite(a) && isFinite(b) && simd_distance_squared(a, b) > configuration.degenerateDistanceSquared ? [(a, a * 0.5 + b * 0.5, b)] : []
            case .quadratic(let p0, let p1, let p2): outline(p0, p1, p2)
            case .cubic(let p0, let p1, let p2, let p3) where isFinite(p0) && isFinite(p1) && isFinite(p2) && isFinite(p3):
                quadratics(p0, p1, p2, p3, tolerance: configuration.cubicTolerance, depth: configuration.maxCubicSubdivisionDepth).flatMap { outline($0.p0, $0.p1, $0.p2) }
            case .cubic: []
            }
        }
    }

    package static func quadratics(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>, _ d: SIMD2<Float>, tolerance: Float, depth: Int) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)]
    {
        let thirdDifference = (d - a) - 3 * (c - b)
        let residual = simd_length_squared(thirdDifference) / 432
        switch residual {
        case (tolerance * tolerance).nextUp... where depth > 0:
            let ab = 0.5 * a + 0.5 * b
            let bc = 0.5 * b + 0.5 * c
            let cd = 0.5 * c + 0.5 * d
            let first = 0.5 * ab + 0.5 * bc
            let second = 0.5 * bc + 0.5 * cd
            let middle = 0.5 * first + 0.5 * second
            return quadratics(a, ab, first, middle, tolerance: tolerance, depth: depth - 1) + quadratics(middle, second, cd, d, tolerance: tolerance, depth: depth - 1)
        default: return [(a, 0.5 * (b + c) + 0.25 * ((b - a) + (c - d)), d)]
        }
    }

    private static func isFinite(_ point: SIMD2<Float>) -> Bool { point.x.isFinite && point.y.isFinite }
}
