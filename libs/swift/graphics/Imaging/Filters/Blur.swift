public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_blur_work {
    public func plan(of scene: any MTLTexture, share: (any MTLTexture)? = nil, opening: (any MTLTexture)? = nil, into picture: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_blur_role: Pass.Plan.Resource?] = [.scene: .texture(scene), .share: share.map { .texture($0) }, .opening: opening.map { .texture($0) }]
        return Pass.Plan(unsafe imaging_blur_plan, self, reading: reading, writing: [.picture: .texture(picture)], library: .imaging)
    }
}

extension imaging_path_blur_work {
    public func plan(of scene: any MTLTexture, share: (any MTLTexture)? = nil, motion: (any MTLTexture)? = nil, into picture: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_blur_role: Pass.Plan.Resource?] = [.scene: .texture(scene), .share: share.map { .texture($0) }, .motion: motion.map { .texture($0) }]
        return Pass.Plan(unsafe imaging_path_blur_plan, self, reading: reading, writing: [.picture: .texture(picture)], library: .imaging)
    }
}
