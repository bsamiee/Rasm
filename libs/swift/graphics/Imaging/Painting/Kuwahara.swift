public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_kuwahara: NativeRecord {
    public func plan(
        of picture: any MTLTexture, radii: (any MTLTexture)? = nil, regions: (any MTLTexture)? = nil, along form: (any MTLTexture)? = nil, into target: any MTLTexture
    ) -> Pass.Plan {
        let isLabeled = regions.map { regions in [.r8Uint, .r16Uint, .r32Uint].contains(regions.pixelFormat) } ?? false
        let fields: [imaging_kuwahara_role: (any MTLTexture)?] = [.picture: picture, .radii: radii, (isLabeled ? .labels : .numbers): regions, .form: form]
        return Pass.Plan(imaging_kuwahara_plan, self, reading: fields.mapValues { field in field.map { .texture($0) } }, writing: [.finished: .texture(target)], library: .imaging)
    }
}
