public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Hatching {
    public func plan(
        of pictures: [imaging_hatching_role: any MTLTexture], in layers: [Hatch_layer], over grounds: [(form: (any MTLTexture)?, area: (any MTLTexture)?)] = [], along structure: imaging_structure,
        moving field: motion_field = .init(), slack: Float = 0.5, interval: Float = 0, into drawing: any MTLTexture, on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let limit = Int(hatch_most_grounds)
        try RenderingError.require(grounds.count <= limit, .capacity(grounds.count, limit: limit))
        let owned = zip(UInt32(0)..., grounds.flatMap { ground in [ground.form, ground.area] }).compactMap { place, texture in
            imaging_hatching_role(rawValue: imaging_hatching_role.grounds.rawValue + place).map { role in (role, texture) }
        }
        let fields = Dictionary(uniqueKeysWithValues: owned).merging(pictures.mapValues(Optional.some)) { ground, _ in ground }
        return Pass.Plan(reading: fields.mapValues { field in field.map { .texture($0) } }, writing: [.drawing: .texture(drawing)], stream: stream, step: step, library: .imaging) {
            request, storage, size, refusal in
            unsafe layers.withUnsafeBufferPointer { rows in
                let work = unsafe imaging_hatching_work(
                    hatching: self, layers: rows.baseAddress, layer_count: UInt32(rows.count), structure: structure, slack: slack, interval: interval, motion: field)
                return unsafe withUnsafePointer(to: work) { work in unsafe imaging_hatching_plan(work, request, storage, size, refusal) }
            }
        }
    }
}
