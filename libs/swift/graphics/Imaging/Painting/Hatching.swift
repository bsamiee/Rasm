public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_hatching {
    public func plan(
        of pictures: [imaging_hatching_role: any MTLTexture], led guides: [imaging_guide: any MTLTexture] = [:], in layers: [imaging_hatch_layer],
        over grounds: [(form: (any MTLTexture)?, area: (any MTLTexture)?)] = [], into drawing: any MTLTexture, on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let owned = try imaging_hatching_role.grounds.numbering(grounds.flatMap { ground in [ground.form, ground.area] }, limit: 2 * Int(imaging_hatch_most_layers))
        let guided = guides.roles(from: imaging_hatching_role.guides).merging(pictures) { guide, _ in guide }
        return unsafe Pass.Plan(imaging_hatching_plan, sampling: owned.merging(guided) { ground, _ in ground }, writing: [.drawing: drawing], stream: stream, step: step) { arena in
            unsafe imaging_hatching_work(hatching: self, layers: arena.buffer(layers), layer_count: UInt32(layers.count))
        }
    }
}
