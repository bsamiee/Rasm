public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Hatching {
    public func plan(
        of pictures: [imaging_hatching_role: any MTLTexture], in layers: [Hatch_layer], along structure: imaging_structure, moving field: motion_field = .init(), slack: Float = 0.5,
        interval: Float = 0, into drawing: any MTLTexture, on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) -> Pass.Plan {
        Pass.Plan(reading: pictures.mapValues { .texture($0) }, writing: [.drawing: .texture(drawing)], stream: stream, step: step, library: .imaging) { request, storage, size, refusal in
            unsafe layers.withUnsafeBufferPointer { rows in
                let work = unsafe imaging_hatching_work(
                    hatching: self, layers: rows.baseAddress, layer_count: UInt32(rows.count), structure: structure, slack: slack, interval: interval, motion: field)
                return unsafe withUnsafePointer(to: work) { work in unsafe imaging_hatching_plan(work, request, storage, size, refusal) }
            }
        }
    }
}
