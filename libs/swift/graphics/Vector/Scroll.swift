public import Rendering
internal import ShadingLayout
public import VectorLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VectorPenLine {
    public static func scroll(
        in region: [VectorPath] = [], along guide: [VectorPath] = [], leaves: [[VectorPath]] = [], widths: [FieldResponse.Knot] = [], by design: vector_scroll = .islimi
    ) throws(RenderingError) -> [Self] {
        let knots = widths.map { knot in field_knot(at: knot.at, value: knot.value) }
        return try made(from: [region, guide] + leaves) { arena, paths, storage, size, refusal in
            unsafe vector_paths_scroll(arena.value(design), paths, paths + 1, leaves.isEmpty ? nil : paths + 2, leaves.count, arena.buffer(knots), knots.count, storage, size, refusal)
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
