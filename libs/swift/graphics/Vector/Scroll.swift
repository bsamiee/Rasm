public import Rendering
internal import ShadingLayout
public import VectorLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VectorPenLine {
    public static func scroll(
        in region: [VectorPath] = [], along guide: [VectorPath] = [], leaves: [[VectorPath]] = [], widths: [FieldResponse.Knot] = [], by design: vector_scroll = .islimi
    ) throws(RenderingError) -> [Self] {
        try RecordArena.with { arena throws(RenderingError) in
            var scroll = design
            var panel = unsafe VectorPath.lent(region, by: arena)
            var stem = unsafe VectorPath.lent(guide, by: arena)
            let drawings = unsafe leaves.map { leaf in unsafe VectorPath.lent(leaf, by: arena) }
            let knots = widths.map { knot in field_knot(at: knot.at, value: knot.value) }
            return try made { storage, size, refusal in unsafe vector_paths_scroll(&scroll, &panel, &stem, drawings, drawings.count, knots, knots.count, storage, size, refusal) }
        }
    }

    public static func scrollField(_ lines: [Self], metersPerUnit: Float = 0.001) -> Field {
        let samples = lines.flatMap(\.samples)
        let waypoints = samples.withUnsafeBufferPointer { samples in
            unsafe [field_waypoint](unsafeUninitializedCapacity: samples.count) { rows, count in
                var paths = unsafe vector_paths()
                unsafe (paths.samples, paths.sample_count) = (samples.baseAddress, samples.count)
                unsafe rows.baseAddress.map { first in unsafe vector_scroll_waypoints(&paths, metersPerUnit, first) }
                count = samples.count
            }
        }
        return Field.stroke(waypoints)
    }
}
