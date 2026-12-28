internal import Algorithms
internal import Dispatch
internal import Foundation
public import ShadingLayout
internal import Synchronization
internal import VectorLayout
public import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum VectorGeometry: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var tileSize: UInt32
        public var parallelPathThreshold: Int
        public var degenerateDistanceSquared: Float

        public static let standard = Self()

        public init(tileSize: UInt32 = 8, parallelPathThreshold: Int = 16, degenerateDistanceSquared: Float = 1e-10) {
            self.tileSize = max(tileSize, 1)
            self.parallelPathThreshold = max(parallelPathThreshold, 1)
            self.degenerateDistanceSquared = max(degenerateDistanceSquared, 0)
        }
    }

    private struct Outline: Hashable, Sendable {
        struct Contour: Hashable { var count: UInt32, closed: Bool }

        let extent: SIMD2<Float>
        let points: [SIMD2<Float>]
        let contours: [Contour]

        var longestCurve: Float { points.chunks(ofCount: 4).lazy.map { curve in curve.adjacentPairs().reduce(0) { way, leg in way + simd_distance(leg.0, leg.1) } }.max() ?? 0 }
    }

    private struct PreparedGeometry: Sendable {
        let origin: SIMD2<Float>
        let outline: Outline
    }

    private struct PreparedPath: Sendable {
        let index: Int
        let path: VectorPath
        let geometry: PreparedGeometry
        let clips: [PreparedGeometry?]
    }

    // --- [SCENES]

    public static func buildScene(
        paths: [VectorPath], viewportWidth: UInt32, viewportHeight: UInt32, backgroundColor: SIMD4<Float> = .zero, coverage: VectorCoverage = .init(), configuration: Configuration = .standard,
        transform: simd_float3x3 = matrix_identity_float3x3, encoding: metal_display_encoding = .linear_srgb, dither: Float = 0
    ) -> VectorScene {
        let viewport = SIMD2(max(viewportWidth, 1), max(viewportHeight, 1))
        let prepared =
            paths.count < max(configuration.parallelPathThreshold, 1) ? preparePaths(paths[...], configuration: configuration) : preparePathsConcurrently(paths, configuration: configuration)
        let built = prepared.reduce(into: (records: VectorRecords(), offsets: [Outline: (first: UInt32, longest: Float)]())) { scene, item in
            func intern(_ outline: Outline) -> (first: UInt32, longest: Float) {
                switch scene.offsets[outline] {
                case let offset?: return offset
                case nil:
                    let first = scene.records.append(points: outline.points, contours: outline.contours.map { ($0.count, $0.closed) })
                    let offset = (first, outline.longestCurve)
                    scene.offsets[outline] = offset
                    return offset
                }
            }
            func shape(_ geometry: PreparedGeometry, stroke: UInt32 = vector_shape.absent, paint: UInt32, rule: vector_fill_rule) -> vector_shape {
                let outline = intern(geometry.outline)
                return vector_shape(
                    transform: .init(rows: (SIMD2(1, 0), SIMD2(0, 1), geometry.origin)), bounds: SIMD4(lowHalf: .zero, highHalf: geometry.outline.extent), longest_curve: outline.longest,
                    first_curve: outline.first, curve_count: UInt32(geometry.outline.points.count / 4), stroke: stroke, paint: paint, mask: vector_shape.absent, over: vector_shape.absent,
                    fill_rule: rule, blend_mode: 0, drawn: 0)
            }
            let path = item.path
            let masks = zip(path.clips, item.clips).reduce(vector_shape.absent) { next, clip in
                let (source, geometry) = clip
                let empty = PreparedGeometry(origin: .zero, outline: .init(extent: .zero, points: [], contours: []))
                var mask = shape(geometry ?? empty, paint: scene.records.append(VectorPaint(SIMD4(1, 1, 1, source.opacity))), rule: source.fillRule)
                mask.mask = next
                return scene.records.append(mask)
            }
            let width = path.strokeWidthUnit.pixelLength(of: path.strokeWidth, in: viewport)
            func outlined() -> UInt32 {
                let stroke = scene.records.append(path.strokeStyle, width: width)
                var line = shape(item.geometry, stroke: stroke, paint: scene.records.append(VectorPaint(path.strokeColor)), rule: .non_zero)
                line.blend_mode = UInt16(path.blendMode.rawValue)
                return scene.records.append(line)
            }
            let over = width.isFinite && width > 0 ? outlined() : vector_shape.absent
            var body = shape(item.geometry, paint: scene.records.append(VectorPaint(path.fillColor)), rule: path.fillRule)
            body.mask = masks
            body.over = over
            body.blend_mode = UInt16(path.blendMode.rawValue)
            body.drawn = 1
            scene.records.bodies.append(scene.records.append(body))
        }
        let view = vector_view(
            transform: .init(c0: .init(transform.columns.0), c1: .init(transform.columns.1), c2: .init(transform.columns.2)), background: backgroundColor, width: viewport.x, height: viewport.y,
            tile_size: max(configuration.tileSize, 1), shape_count: UInt32(built.records.shapes.count), segment_capacity: 0, tolerance: coverage.tolerance, dither: dither, encoding: encoding)
        return VectorScene(view: view, records: built.records, pathIndices: prepared.map(\.index), uniqueCount: built.offsets.count)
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
            let dots = path.strokeWidth.isFinite && path.strokeWidth > 0 && (path.strokeStyle.startCap != .butt || path.strokeStyle.endCap != .butt)
            return prepareGeometry(path.subpaths, configuration: configuration, dots: dots).map { geometry in
                PreparedPath(index: index, path: path, geometry: geometry, clips: path.clips.map { prepareGeometry($0.subpaths, configuration: configuration) })
            }
        }
    }

    private static func prepareGeometry(_ subpaths: [VectorSubpath], configuration: Configuration, dots: Bool = false) -> PreparedGeometry? {
        let curves = subpaths.flatMap { subpath in
            let finite = subpath.closedSegments.map(\.controls).filter { $0.allSatisfy(isFinite) }
            let extended = finite.filter { curve in curve.dropFirst().contains { simd_distance_squared($0, curve[0]) > configuration.degenerateDistanceSquared } }
            let present = extended.isEmpty && dots ? finite.prefix(1).map { Array(repeating: $0[0], count: $0.count) } : extended
            return present.chunked { previous, next in previous[3] == next[0] }.map { chunk in
                (points: chunk.flatMap(\.self), contour: Outline.Contour(count: UInt32(chunk.count), closed: subpath.closed && chunk.first?[0] == chunk.last?[3]))
            }
        }
        let points = curves.flatMap(\.points)
        let low = points.reduce(SIMD2(repeating: .infinity), simd_min)
        let extent = points.reduce(SIMD2(repeating: -.infinity), simd_max) - low
        let contours = curves.map(\.contour)
        switch UInt32(exactly: points.count) {
        case let count? where count > 0 && isFinite(low) && isFinite(extent):
            return PreparedGeometry(origin: low, outline: Outline(extent: extent, points: points.map { $0 - low }, contours: contours))
        default: return nil
        }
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

    private static func splitQuadratic(
        _ p0: SIMD2<Float>, _ p1: SIMD2<Float>, _ p2: SIMD2<Float>, at t: Float
    ) -> ((p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>), (p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>)) {
        let q0 = simd_mix(p0, p1, SIMD2<Float>(repeating: t))
        let q1 = simd_mix(p1, p2, SIMD2<Float>(repeating: t))
        let mid = simd_mix(q0, q1, SIMD2<Float>(repeating: t))
        return ((p0, q0, mid), (mid, q1, p2))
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
