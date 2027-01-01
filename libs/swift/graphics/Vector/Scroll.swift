public import Rendering
internal import ShadingLayout
public import VectorLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VectorPenLine {
    public static func scroll(
        in region: [VectorPath] = [], along guide: [VectorPath] = [], leaves: [[VectorPath]] = [], widths: [FieldResponse.Knot] = [], by design: vector_scroll = .islimi
    ) throws(RenderingError) -> [Self] {
        _ = try UInt32(rows: widths.count)
        try RenderingError.require(widths.allSatisfy { knot in knot.at.isFinite && knot.value.x.isFinite }, .parameters)
        return try RecordArena.with { arena throws(RenderingError) in
            let knots = unsafe FieldResponse(knots: widths).record(in: arena).knots
            @unsafe func grow(_ forms: UnsafePointer<vector_paths>?) throws(RenderingError) -> [Self] {
                var design = design
                return try unsafe VectorPath.withPaths(region, by: arena) { boundary throws(RenderingError) in
                    try made(from: guide) { _, stem, storage, size, refusal in
                        unsafe vector_paths_scroll(&design, &boundary, stem, forms, leaves.count, knots.first, Int(knots.count), storage, size, refusal)
                    }
                }
            }
            switch leaves.count {
            case 0: return try unsafe grow(nil)
            case 1: return try unsafe VectorPath.withPaths(leaves[0], by: arena) { leaf throws(RenderingError) in try unsafe grow(&leaf) }
            default:
                let forms = try unsafe leaves.map { leaf throws(RenderingError) in try unsafe VectorPath.lent(leaf, by: arena) }
                return try unsafe grow(forms)
            }
        }
    }

    public static func scrollField(_ lines: [Self], metersPerUnit: Float = 0.001) -> Field {
        let samples = lines.count == 1 ? lines[0].samples : lines.flatMap(\.samples)
        let waypoints: [field_waypoint] =
            samples.isEmpty
            ? []
            : samples.withUnsafeBufferPointer { samples in
                unsafe Array(unsafeUninitializedCapacity: samples.count) { rows, count in
                    var paths = unsafe vector_paths()
                    unsafe (paths.samples, paths.sample_count) = (samples.baseAddress, samples.count)
                    unsafe vector_scroll_waypoints(&paths, metersPerUnit, rows.baseAddress.unsafelyUnwrapped)
                    count = samples.count
                }
            }
        return Field.stroke(waypoints)
    }
}
