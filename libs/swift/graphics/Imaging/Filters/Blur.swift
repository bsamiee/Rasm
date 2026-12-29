public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_blur_work {
    public func plan(of scene: any MTLTexture, share: (any MTLTexture)? = nil, opening: (any MTLTexture)? = nil, into picture: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_blur_plan, self, sampling: [imaging_blur_role.scene: scene, .share: share, .opening: opening], writing: [.picture: picture])
    }
}

extension imaging_path_blur_work {
    public func plan(of scene: any MTLTexture, share: (any MTLTexture)? = nil, motion: (any MTLTexture)? = nil, into picture: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_path_blur_plan, self, sampling: [imaging_blur_role.scene: scene, .share: share, .motion: motion], writing: [.picture: picture])
    }
}
