public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_peak_key {
    public func plan(of picture: any MTLTexture, into matte: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_peak_key_plan, self, sampling: [imaging_peak_key_role.picture: picture], writing: [.matte: matte])
    }
}
