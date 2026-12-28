public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_noise {
    public func plan(of picture: any MTLTexture, profile: (any MTLTexture)? = nil, into quiet: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_noise_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .profile: profile.map { .texture($0) }]
        return Pass.Plan(imaging_noise_plan, self, reading: reading, writing: [.quiet: .texture(quiet)], library: .imaging)
    }
}

extension imaging_deconvolution {
    public func plan(of picture: any MTLTexture, blurredBy spread: any MTLTexture, into restored: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_deconvolution_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .spread: .texture(spread)]
        return Pass.Plan(imaging_deconvolution_plan, self, reading: reading, writing: [.restored: .texture(restored)], library: .imaging)
    }
}

extension imaging_guided_filter {
    public func plan(of picture: any MTLTexture, guide: (any MTLTexture)? = nil, weights: (any MTLTexture)? = nil, into smoothed: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_guided_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .guide: guide.map { .texture($0) }, .weights: weights.map { .texture($0) }]
        return Pass.Plan(imaging_guided_filter_plan, self, reading: reading, writing: [.smoothed: .texture(smoothed)], library: .imaging)
    }
}
