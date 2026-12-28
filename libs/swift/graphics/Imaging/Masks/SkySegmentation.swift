public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_sky {
    public func plan(of picture: any MTLTexture, matte: (any MTLTexture)? = nil, profile: (any MTLTexture)? = nil, into role: imaging_sky_role = .sky, _ target: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_sky_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .matte: matte.map { .texture($0) }, .profile: profile.map { .texture($0) }]
        return Pass.Plan(unsafe imaging_sky_plan, self, size: SIMD2(picture.width, picture.height), reading: reading, writing: [role: .texture(target)], library: .imaging)
    }
}
