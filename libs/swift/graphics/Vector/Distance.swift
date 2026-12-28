internal import Algorithms
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import VectorLayout
public import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VectorPath {
    public func distance(
        within reach: Float, rule: vector_fill_rule = .nonzero, placedBy transform: simd_float3x3 = matrix_identity_float3x3, flatness: Float = 0x1p-9, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.require(reach.isFinite && reach >= 0 && points.allSatisfy(\.isFinite), .parameters)
        func placed(_ point: SIMD2<Float>, weight: Float = 1) -> SIMD3<Float> { weight * simd_mul(transform, SIMD3<Float>(point, 1)) }
        let arcs = curves.flatMap { curve in
            let controls = [placed(curve.start), placed(curve.start_control, weight: curve.weight), placed(curve.end_control, weight: curve.weight), placed(curve.end)]
            return Self.arcs(controls, within: max(flatness, 0x1p-11))
        }
        let count = UInt32(arcs.count)
        let size = unsafe vector_outline_tree_size(arcs, count)
        try RenderingError.require(size > 0, .capacity(arcs.count, limit: Int(field_tree_leaf_limit) / 2))
        let device = target.device
        let traced = try device.buffer(of: UInt8.self, count: size, options: .storageModeShared, label: "VectorOutline")
        let edges = try device.buffer(of: UInt8.self, count: size, options: .storageModeShared, label: "VectorEdges")
        let tree = unsafe traced.contents().bindMemory(to: field_tree.self, capacity: 1)
        unsafe vector_outline_tree_write(arcs, count, tree)
        unsafe edges.contents().copyMemory(from: traced.contents(), byteCount: size)
        let request = vector_nearest_request(frame: .unplaced, reach: reach, shape_count: 1, merged: 0, hit_count: 0)
        let shared: [Pass.Argument?] = [.buffer(traced), .buffer(edges), .value(UInt32(rule.rawValue)), .value(request)]
        let pieces = unsafe Int(tree.pointee.leaf_count) / 2
        let cut = Pass("vector_outline_edges", bindings: Pass.bindings(buffers: shared), library: .bundle(VectorScene.shaders), grid: .threads(MTLSize(width: pieces, height: 1, depth: 1)))
        return (pieces > 0 ? [cut] : []) + [Pass("vector_nearest_grid", bindings: Pass.bindings([target], buffers: shared), library: .bundle(VectorScene.shaders))]
    }

    private var curves: [vector_curve] {
        let arena = RecordArena()
        defer { withExtendedLifetime(arena) {} }
        let paths = unsafe vector_paths(
            paths: arena.list([record]), path_count: 1, verbs: arena.list(verbs), verb_count: verbs.count, points: arena.list(points), point_count: points.count,
            weights: arena.list(weights), weight_count: weights.count, samples: nil, sample_count: 0)
        let found = unsafe vector_paths_outline(paths, nil, nil, nil)
        var curves = [vector_curve](repeating: vector_curve(), count: Int(found.curve_count))
        var contours = [vector_contour](repeating: vector_contour(), count: Int(found.contour_count))
        _ = unsafe vector_paths_outline(paths, &curves, &contours, nil)
        let closing = contours.filter { contour in contour.closed == 0 }.map { contour in
            vector_curve(from: curves[Int(contour.first_curve + contour.curve_count - 1)].end, to: curves[Int(contour.first_curve)].start)
        }
        return curves + closing
    }

    private static func arcs(_ controls: [SIMD3<Float>], within flatness: Float, depth: Int = 16) -> [vector_arc] {
        let places = controls.map { control in SIMD2(control.x, control.y) / control.z }
        let bend = (places[3] - places[0]) - 3 * (places[2] - places[1])
        let depths = controls.map(\.z)
        let (least, most) = (depths.min() ?? 0, depths.max() ?? 0)
        let spread = most / least - 1
        let reach = places.map { place in simd_distance(place, places[0]) }.max() ?? 0
        let isFlat = simd_length(bend) <= flatness * Float(432).squareRoot() && spread * reach <= flatness
        switch least {
        case ...0: return []
        case _ where isFlat || depth == 0:
            return [vector_arc(start: places[0], control: 0.75 * (places[1] + places[2]) - 0.25 * (places[0] + places[3]), end: places[3], placed: 0)]
        default:
            let halves = (1..<controls.count).reductions(controls) { row, _ -> [SIMD3<Float>] in zip(row, row.dropFirst()).map { one, next in 0.5 * (one + next) } }
            return arcs(halves.compactMap(\.first), within: flatness, depth: depth - 1) + arcs(halves.reversed().compactMap(\.last), within: flatness, depth: depth - 1)
        }
    }
}
