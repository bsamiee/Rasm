public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_kuwahara {
    public func plan(of picture: any MTLTexture, radii: (any MTLTexture)? = nil, regions: (any MTLTexture)? = nil, along form: (any MTLTexture)? = nil, into target: any MTLTexture) -> Pass.Plan {
        let region: imaging_kuwahara_role = [.r8Uint, .r16Uint, .r32Uint].contains(regions?.pixelFormat ?? .invalid) ? .labels : .numbers
        return Pass.Plan(unsafe imaging_kuwahara_plan, self, sampling: [.picture: picture, .radii: radii, region: regions, .form: form], writing: [.finished: target])
    }
}
