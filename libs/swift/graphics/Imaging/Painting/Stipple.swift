public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_stipple {
    public func plan(
        of picture: any MTLTexture, from start: (any MTLTexture)? = nil, along form: (any MTLTexture)? = nil, stamp: (any MTLTexture)? = nil,
        moved motion: (picture: any MTLTexture, field: shading_motion_field)? = nil, interval: Float = 0, into target: any MTLTexture, sites: (any MTLTexture)? = nil,
        on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) -> Pass.Plan {
        let fields: [imaging_stipple_role: (any MTLTexture)?] = [.picture: picture, .start: start, .form: form, .stamp: stamp, .motion: motion?.picture]
        let written: [imaging_stipple_role: (any MTLTexture)?] = [.finished: target, .sites: sites]
        var record = self
        (record.motion, record.interval) = (motion?.field ?? shading_motion_field(), interval)
        return Pass.Plan(
            unsafe imaging_stipple_plan, record, size: SIMD2(picture.width, picture.height), reading: fields.mapValues { field in field.map { .texture($0) } },
            writing: written.compactMapValues { texture in texture.map { .texture($0) } }, stream: stream, step: step, library: .imaging)
    }
}
