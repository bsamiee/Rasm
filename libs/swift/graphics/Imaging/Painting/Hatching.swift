public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_hatching {
    public func plan(
        of pictures: [imaging_hatching_role: any MTLTexture], led guides: [imaging_guide: any MTLTexture] = [:], in layers: [imaging_hatch_layer],
        over grounds: [(form: (any MTLTexture)?, area: (any MTLTexture)?)] = [], into drawing: any MTLTexture, on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let limit = Int(imaging_hatch_most_layers)
        try RenderingError.require(layers.count <= limit, .capacity(layers.count, limit: limit))
        var read = try imaging_hatching_role.grounds.numbering(pairs: grounds, limit: limit) { ($0.form, $0.area) }
        read.merge(guides.roles(from: imaging_hatching_role.guides)) { ground, _ in ground }
        read.merge(pictures) { guided, _ in guided }
        return Pass.Plan(reading: read.resources, writing: [.drawing: .texture(drawing)], stream: stream, step: step, library: .imaging) { request, storage, bytes, refusal in
            layers.withUnsafeBufferPointer { layers in
                var work = unsafe imaging_hatching_work(hatching: self, layers: layers.baseAddress, layer_count: UInt32(layers.count))
                return unsafe imaging_hatching_plan(&work, request, storage, bytes, refusal)
            }
        }
    }
}
