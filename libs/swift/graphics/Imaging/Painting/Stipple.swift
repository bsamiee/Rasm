public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_stipple {
    public func plan(
        of picture: any MTLTexture, from start: (any MTLTexture)? = nil, along form: (any MTLTexture)? = nil, stamp: (any MTLTexture)? = nil, into target: any MTLTexture,
        sites: (any MTLTexture)? = nil, on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) -> Pass.Plan {
        let fields: [imaging_stipple_role: (any MTLTexture)?] = [.picture: picture, .start: start, .form: form, .stamp: stamp]
        let written: [imaging_stipple_role: (any MTLTexture)?] = [.finished: target, .sites: sites]
        return Pass.Plan(
            imaging_stipple_plan, self, size: SIMD2(picture.width, picture.height), reading: fields.mapValues { field in field.map { .texture($0) } },
            writing: written.compactMapValues { texture in texture.map { .texture($0) } }, stream: stream, step: step, library: .imaging)
    }
}
