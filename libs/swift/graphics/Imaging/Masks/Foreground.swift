public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_foreground {
    public func plan(
        of picture: any MTLTexture, matte: any MTLTexture, before scene: (any MTLTexture)? = nil, relit parts: (cutout: any MTLTexture, backdrop: any MTLTexture)? = nil,
        moved motion: (picture: any MTLTexture, field: motion_field)? = nil, interval: Float? = nil, into results: [imaging_foreground_role: any MTLTexture], on stream: Pass.Plan.Stream? = nil,
        step: Int? = nil
    ) -> Pass.Plan {
        let reading: [imaging_foreground_role: (any MTLTexture)?] = [
            .picture: picture, .matte: matte, .scene: scene, .cutout: parts?.cutout, .backdrop: parts?.backdrop, .motion: motion?.picture
        ]
        var record = self
        (record.motion, record.interval) = (motion?.field ?? self.motion, interval ?? self.interval)
        return Pass.Plan(
            unsafe imaging_foreground_plan, record, size: SIMD2(picture.width, picture.height), reading: reading.mapValues { texture in texture.map { .texture($0) } },
            writing: results.mapValues { texture in .texture(texture) }, stream: stream, step: step, library: .imaging)
    }
}
